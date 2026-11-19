#!/usr/bin/env python3
"""Write the proof-of-life timestamp that #279's freshness gate will read.

WHY A HEARTBEAT AT ALL. A scheduled job cannot report its own absence: if Woodpecker stops
firing, the tracking issue simply stops changing, which is byte-identical to "clean". The
answer is to make every PR the watchdog -- `gates` asks "when did the audit last run?" and
fails if the answer is too long ago. That question needs an answer a PR pipeline can read
without holding any new credential.

WHY NOT `main`. The obvious place for a heartbeat file is the default branch, and it is not
available: this repository has an active ruleset `protect main` whose branch condition is
`include: ["refs/heads/main"]`, and its only bypass actors are OrganizationAdmin and
RepositoryRole. A timer writing a heartbeat to main would therefore need a ruleset bypass on
a credential that runs unattended -- the exact grant this repo's own runbook argues against
("a scheduled job should never hold merge rights"). Writing to a *dedicated* branch needs no
bypass, because both active rulesets cover `refs/heads/main` and nothing else, and a leaked
token still cannot touch main.

WHY THE CONTENTS API AND NOT `git push`. The pipeline's staged credential
(`/etc/woodpecker-git-credentials`) is a read-only clone token, and a token embedded in a
push URL or `http.extraheader` shows up in the process list of the container and, on a
`set -x` debugging run, in the log. The Contents API takes it in an Authorization header,
which is not echoed anywhere. It also works when the job never cloned anything.

WHAT THIS FILE DOES NOT DECIDE. It writes a timestamp; `ops/ci/audit-staleness.py` decides
whether that timestamp is fresh. Keeping the writer and the judge apart is what lets #279
choose where the truth lives without redoing the arithmetic -- and the judge already accepts
this file directly via `--last-run-file`.

Fail-closed rules, each of which is a way heartbeats go wrong in practice:

* refuses to write `main` (or `MAIN`), citing the ruleset, so a future "simplification"
  cannot quietly require a bypass;
* refuses an unusable timestamp: no UTC offset, epoch digits, `yesterday`, or empty all fail,
  because a heartbeat nobody can parse is indistinguishable from a dead cron;
* requires `--triggered-by`, because the repo rule is that a report states whether a human,
  a schedule, or an agent produced it, and this file is the only record for a run nobody
  watched;
* refuses to overwrite a NEWER heartbeat with an older one (a skewed agent would otherwise
  leave a permanently misleading timestamp that no later run would correct);
* re-reads after writing and compares, because "the PUT returned 200" is not evidence that
  the stored content is what was sent;
* redacts the token from everything it prints, including a server error that echoes it.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

EXIT_OK = 0
EXIT_FAIL = 2
DEFAULT_BRANCH = "audit-heartbeat"
DEFAULT_PATH = "audit-heartbeat.json"
DEFAULT_REPO = "metabolomics-us/fiehnlab-slurm-cluster"
DEFAULT_API = "https://api.github.com"
# The branches a timer must never write, however convenient they look. Matched case-folded
# because refs are case-sensitive on GitHub and a `MAIN` bypass attempt is not hypothetical.
PROTECTED = frozenset({"main"})
SCHEMA = 1


class Fatal(Exception):
    """A reason to stop that is this script's answer, not a crash."""


def redact(text: str, secret: str) -> str:
    """Strip the bearer token from anything about to be printed."""
    if not secret:
        return text
    return text.replace(secret, "REDACTED")


def parse_ts(value: str) -> datetime:
    """Parse a timestamp that must carry an explicit UTC offset.

    The judge compares against UTC and treats a naive timestamp as unreadable, so accepting
    one here would write a heartbeat that only fails later, in a different script, on a PR
    the operator is not looking at.
    """
    if not value or not value.strip():
        raise Fatal("timestamp is empty; a heartbeat with no timestamp proves nothing")
    raw = value.strip()
    # fromisoformat accepts 'Z' only on 3.11+, so normalise rather than depend on the
    # interpreter version on whichever agent runs the cron.
    candidate = raw[:-1] + "+00:00" if raw.endswith("Z") else raw
    try:
        dt = datetime.fromisoformat(candidate)
    except ValueError as exc:
        raise Fatal(
            f"{value!r} is not an ISO-8601 timestamp ({exc}); refusing to write a heartbeat "
            "the judge would later call unreadable"
        ) from exc
    if dt.tzinfo is None:
        raise Fatal(
            f"{value!r} has no UTC offset; write e.g. 2026-11-19T05:33:00Z. A naive timestamp "
            "is reported as 'not fresh' by audit-staleness.py, which looks like a dead cron"
        )
    if dt.utcoffset().total_seconds() != 0:
        raise Fatal(f"{value!r} is not UTC; the heartbeat is compared in UTC")
    return dt.astimezone(timezone.utc)


def would_rewind(existing_ran_at: str | None, new_ran_at: str) -> bool:
    """True if writing new_ran_at would move the recorded timestamp backwards."""
    if not existing_ran_at:
        return False
    try:
        existing = parse_ts(existing_ran_at)
    except Fatal:
        # An unparseable existing heartbeat is not a reason to preserve it: overwriting is
        # the repair. The caller reports that the previous record was unreadable.
        return False
    return parse_ts(new_ran_at) < existing


def build_payload(
    *,
    ran_at: str,
    verdict: str,
    status: str,
    triggered_by: str,
    tracker: str,
    branch: str,
) -> dict:
    """Build the Contents API request body for one heartbeat."""
    parse_ts(ran_at)  # validate before encoding anything
    if not verdict.strip():
        raise Fatal(
            "verdict is empty; record clean, overrides-found or inconclusive -- an empty "
            "verdict cannot be reported on later"
        )
    if not triggered_by.strip():
        raise Fatal(
            "triggered_by is empty; the repo rule is that a report states whether a human, "
            "the schedule, or an agent ran it, and this file is the only record of a run "
            "nobody watched"
        )
    doc = {
        "schema": SCHEMA,
        "ran_at": ran_at.strip(),
        "verdict": verdict.strip(),
        "status": status.strip() or "ok",
        "triggered_by": triggered_by.strip(),
        "tracker": tracker.strip(),
    }
    body = {
        "message": f"audit heartbeat {doc['ran_at']} ({doc['verdict']})",
        "content": base64.b64encode(
            (json.dumps(doc, indent=2, sort_keys=True) + "\n").encode()
        ).decode(),
        "branch": branch,
    }
    return body


def guard_branch(branch: str) -> str:
    """Refuse branches a scheduled job must not write, before any request is made."""
    if branch.strip().casefold() in PROTECTED:
        raise Fatal(
            f"refusing to write branch {branch!r}: `protect main` is an active ruleset whose "
            "condition is include:[refs/heads/main], bypassable only by OrganizationAdmin or "
            "RepositoryRole. Writing here would need a ruleset bypass on a timer-held "
            f"credential. Use the dedicated branch (default {DEFAULT_BRANCH}), which sits "
            "outside both active rulesets while main stays protected from the same token."
        )
    if not branch.strip():
        raise Fatal("branch is empty")
    return branch.strip()


class GitHub:
    """The three Contents API calls a heartbeat needs, with the token kept out of output."""

    def __init__(self, base: str, repo: str, token: str) -> None:
        self.base = base.rstrip("/")
        self.repo = repo
        self.token = token

    def _call(self, method: str, path: str, body: dict | None = None) -> tuple[int, dict | str]:
        url = self.base + path
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(
            url,
            data=data,
            method=method,
            headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
                "Content-Type": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:  # noqa: S310 - fixed host
                raw = resp.read().decode("utf-8", "replace")
                return resp.status, self._json(raw, method, path)
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", "replace")[:400]
            if exc.code == 404:
                return 404, {}
            raise RuntimeError(
                redact(f"{method} {path} -> HTTP {exc.code}: {raw.strip()}", self.token)
            ) from exc
        except (urllib.error.URLError, TimeoutError) as exc:
            raise RuntimeError(
                redact(f"{method} {path} -> cannot reach {self.base}: {exc.reason}", self.token)
            ) from exc

    def _json(self, raw: str, method: str, path: str) -> dict:
        try:
            parsed = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise RuntimeError(
                f"{method} {path} -> response is not JSON ({exc}): {raw[:80]!r}"
            ) from exc
        return parsed if isinstance(parsed, dict) else {"value": parsed}

    def read(self, path: str, branch: str) -> tuple[str | None, str | None]:
        """Return (sha, ran_at) of the current heartbeat, or (None, None) if absent."""
        q = urllib.parse.urlencode({"ref": branch})
        status, doc = self._call("GET", f"/repos/{self.repo}/contents/{path}?{q}")
        if status == 404:
            return None, None
        sha = str(doc.get("sha", "")) or None
        encoded = doc.get("content", "")
        if not isinstance(encoded, str) or not encoded:
            return sha, None
        try:
            live = json.loads(base64.b64decode(encoded).decode())
        except Exception as exc:
            # Report it, do not die on it: the repair is to overwrite, and a broken record
            # must not become a reason the heartbeat stops being written.
            print(f"NOTE: existing heartbeat on {branch} is unreadable ({exc}); overwriting",
                  file=sys.stderr)
            return sha, None
        return sha, live.get("ran_at")

    def write(self, path: str, body: dict) -> None:
        status, _ = self._call("PUT", f"/repos/{self.repo}/contents/{path}", body)
        if status not in (200, 201):
            raise RuntimeError(f"PUT contents -> unexpected HTTP {status}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Write the audit heartbeat to a dedicated branch")
    ap.add_argument("--ran-at", required=True, help="UTC timestamp of this run, e.g. ...Z")
    ap.add_argument("--verdict", required=True, help="clean | overrides-found | inconclusive")
    ap.add_argument("--status", default="ok", help="ok | failed (did the pipeline report)")
    ap.add_argument("--triggered-by", required=True,
                    help='provenance: "cron (schedule)", "human", "agent ..."')
    ap.add_argument("--tracker", default=f"{DEFAULT_REPO}#277")
    ap.add_argument("--branch", default=DEFAULT_BRANCH)
    ap.add_argument("--path", default=DEFAULT_PATH)
    ap.add_argument("--repo", default=os.environ.get("CI_REPO", DEFAULT_REPO))
    ap.add_argument("--api", default=os.environ.get("API_BASE_URL", DEFAULT_API))
    ap.add_argument("--commit", action="store_true",
                    help="actually write; without this flag nothing is contacted")
    args = ap.parse_args(argv)

    try:
        branch = guard_branch(args.branch)
        body = build_payload(
            ran_at=args.ran_at,
            verdict=args.verdict,
            status=args.status,
            triggered_by=args.triggered_by,
            tracker=args.tracker,
            branch=branch,
        )
    except Fatal as exc:
        print(f"heartbeat refused: {exc}", file=sys.stderr)
        return EXIT_FAIL

    doc_preview = json.loads(base64.b64decode(body["content"]).decode())
    if not args.commit:
        print(f"dry-run (no write, no network): {args.repo}@{branch}:{args.path}")
        for key in ("ran_at", "verdict", "status", "triggered_by", "tracker"):
            print(f"  {key} = {doc_preview[key]}")
        print(f"  pass --commit to write it (needs GATE_AUDIT_TOKEN with contents:write)")
        return EXIT_OK

    token = os.environ.get("GATE_AUDIT_TOKEN", "").strip()
    if not token:
        # Before any socket: a missing credential must read as a missing credential.
        print(
            f"heartbeat refused: GATE_AUDIT_TOKEN is unset, so nothing was written to "
            f"{args.repo}@{branch}. It needs contents:write on this repository only; note "
            "that the same token still cannot write main, which is protected by ruleset.",
            file=sys.stderr,
        )
        return EXIT_FAIL

    api = GitHub(args.api, args.repo, token)
    try:
        sha, existing = api.read(args.path, branch)
        if would_rewind(existing, args.ran_at):
            raise Fatal(
                f"the heartbeat on {branch} already records {existing!r}, newer than the "
                f"{args.ran_at!r} this run wants to write; refusing to rewind it. This is "
                "clock skew on the runner, and silently overwriting would leave a timestamp "
                "no later run corrects."
            )
        if existing:
            body["sha"] = sha
        api.write(args.path, body)
        # Verify from the server's answer rather than trusting the PUT's status code.
        _, stored = api.read(args.path, branch)
        if stored != args.ran_at.strip():
            raise Fatal(
                f"wrote ran_at={args.ran_at!r} but the server now reports {stored!r}; the "
                "heartbeat is not what we asked for and must not be believed"
            )
        print(f"heartbeat written: {args.repo}@{branch}:{args.path} "
              f"ran_at={doc_preview['ran_at']} verdict={doc_preview['verdict']} "
              f"by={doc_preview['triggered_by']}")
        return EXIT_OK
    except (Fatal, RuntimeError) as exc:
        print(redact(f"heartbeat failed: {exc}", token), file=sys.stderr)
        return EXIT_FAIL


if __name__ == "__main__":
    sys.exit(main())
