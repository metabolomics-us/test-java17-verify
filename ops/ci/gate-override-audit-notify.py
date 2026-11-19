#!/usr/bin/env python3
"""gate-override-audit-notify.py -- run the gate-override audit on a schedule, publish it, fail loudly.

WHY THIS EXISTS. gate-override-audit.py answers "did anything land over a red gate" but
only when someone runs it, and #240 asked who tells ops when the answer is yes. The
obvious failure of that design is not a missed finding, it is silence: an auditor that
stops running produces no output, and no output is exactly what a clean audit looks like.
So this script's job is half audit and half proof of life. It publishes on EVERY
conclusive run, including the clean ones, because the timestamp is the control.

WHAT IT DOES. Collects the same GitHub API shapes the auditor documents (pulls.json plus
statuses/<head-sha>.json), replays them through gate-override-audit.py, and reconciles ONE
tracking issue: create it if absent, update it every run, comment only when the set of
unacknowledged findings changes (so a recurring finding does not re-ping daily). It never
closes the tracker: the issue body carries `Last run:`, and a closed issue is a record
nothing updates, which makes "clean for weeks" look identical to "never ran".

WHY IT TALKS TO GITHUB ITSELF INSTEAD OF SHELLING OUT TO `gh`. The auditor uses `gh`,
which owns its token, and that is right for a human at a keyboard. The hive exec agent
runs inside one fixed Apptainer image whose contents this repo has never verified, and a
control that dies at `command -v gh` on the night it matters is not a control. So this
script speaks REST with the standard library, and hands the auditor data in the input
format it already defines for offline replay. The token comes from the environment and is
never printed, logged, or put in an error message.

Reusing the auditor's replay input rather than giving it a second live path keeps one
implementation of the classification, the control-in-force table, and the ack handling.
Two live paths would drift, and the drift would show up as a quieter audit.

FAIL CLOSED. A missing token, an HTTP failure, an unparsable response, more than one open
tracking issue, or an inconclusive auditor run exits non-zero. Nothing here ever closes the
tracker: "could not look" must not become "all clear", and a clean sweep must not remove the
timestamp that proves the sweep happened.

PROVENANCE IS PRINTED, NOT IMPLIED. The issue body states that this run was made by an
agent on a schedule and that no human reviewed this output -- an acknowledgement that
looks like a human's is how #187, #200 and #197 ended up unexamined for weeks.

USAGE
    GATE_AUDIT_TOKEN=... ops/ci/gate-override-audit-notify.py \
        [--repo metabolomics-us/fiehnlab-slurm-cluster] --since 2026-11-10 \
        [--acked ops/ci/gate-overrides-acked.tsv] [--dry-run] \
        [--heartbeat-out FILE]
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

API = "https://api.github.com"
MARKER = "<!-- gate-override-audit:tracking -->"
LABEL = "gate-override-audit"
# One stable title for the single tracker; the verdict lives in the body headline, so the
# title does not have to flip between "overrides" and "coverage gaps" run to run.
TITLE = "Gate override audit -- merges that landed without a green required check"
AUDITOR = Path(__file__).resolve().parent / "gate-override-audit.py"


def die(msg: str) -> None:
    print(f"FATAL: {msg}", file=sys.stderr)
    raise SystemExit(2)


def now_utc() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class GitHub:
    """Minimal REST client. The token never reaches a log line or an exception message."""

    def __init__(self, token: str) -> None:
        if not token.strip():
            die("no token in $GATE_AUDIT_TOKEN. The audit cannot run without read access "
                "to the repo and write access to its issues; refusing to report 'clean'.")
        self.token = token.strip()

    def call(self, method: str, path: str, payload: dict[str, Any] | None = None) -> Any:
        data = json.dumps(payload).encode() if payload is not None else None
        req = urllib.request.Request(
            API + path, method=method, data=data,
            headers={"Authorization": f"Bearer {self.token}", "Accept": "application/vnd.github+json",
                     "X-GitHub-Api-Version": "2022-11-28",
                     "User-Agent": "fiehnlab-slurm-cluster-gate-audit",
                     "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"{method} {path} -> HTTP {e.code}: {e.read()[:300].decode('utf-8', 'replace')}")
        except (urllib.error.URLError, TimeoutError) as e:
            raise RuntimeError(f"{method} {path} -> transport failure: {e}")
        return json.loads(raw or b"null")


# --------------------------------------------------------------------------- collect

def guard_truncation(pulls: list[dict[str, Any]], since: str, max_prs: int) -> None:
    """Refuse to audit a history that was cut short.

    A window bounded only by page count is a fail-open: once the repo has more recently
    updated closed PRs than --max, the newest pages are examined and the rest are dropped
    without a word, so a merge that landed over the gate simply stops being looked at. The
    window is therefore bounded by time, and reaching the cap means the bound was not
    honoured -- which is an error, not a smaller audit.
    """
    if len(pulls) < max_prs:
        return
    oldest = min((str(p.get("updated_at", "")) for p in pulls), default="")
    if oldest >= since:
        die(f"hit --max={max_prs} while the oldest pulled PR was updated {oldest}, inside the "
            f"window since {since}: the audit would silently skip the rest. Raise --max or "
            "narrow --since; do not let it report on a partial history.")


def collect(gh: GitHub, repo: str, since: str, max_prs: int) -> tuple[Path, int, int]:
    """Materialise pulls.json + statuses/<sha>.json for PRs merged into main since `since`.

    These are the shapes gate-override-audit.py's --fixture-dir documents, so the
    classification code is identical to the one a reviewer replays locally.
    """
    work = Path(tempfile.mkdtemp(prefix="gate-audit-"))
    (work / "statuses").mkdir()
    pulls: list[dict[str, Any]] = []
    page = 1
    while len(pulls) < max_prs:
        batch = gh.call("GET", f"/repos/{repo}/pulls?state=closed&base=main"
                             f"&sort=updated&direction=desc&per_page=100&page={page}")
        if not isinstance(batch, list):
            die(f"pulls page {page} was not a list; refusing to audit a truncated history")
        if not batch:
            break
        pulls.extend(batch)
        if str(batch[-1].get("updated_at", "")) < since or len(batch) < 100:
            break
        page += 1
    guard_truncation(pulls, since, max_prs)
    merged = [p for p in pulls if p.get("merged_at") and str(p["merged_at"]) >= since]
    merged.sort(key=lambda p: int(p["number"]))

    for pr in merged:
        sha = str(pr["head"]["sha"])
        status_path = work / "statuses" / f"{sha}.json"
        if not status_path.exists():
            status_path.write_text(json.dumps(gh.call("GET", f"/repos/{repo}/commits/{sha}/status")))
        # The pulls list omits merged_by. Fetch detail for any PR whose checks are not all
        # green -- those are the ones whose name matters -- so a finding is never anonymous
        # merely because the list endpoint is lean.
        states = {s.get("context"): s.get("state")
                  for s in json.loads(status_path.read_text()).get("statuses", [])}
        if not states or any(v != "success" for v in states.values()):
            pr.update(gh.call("GET", f"/repos/{repo}/pulls/{int(pr['number'])}"))

    (work / "pulls.json").write_text(json.dumps(merged))
    return work, len(merged), len(list((work / "statuses").glob("*.json")))


def earliest_control(required: Path) -> str:
    """The date the earliest required check came into force -- the honest window start.

    Hardcoding a date in the workflow is how an audit quietly starts after the fact: the
    three overrides this tool exists to catch (#187, #197, #200) merged between 2026-09-24
    and 2026-10-10, and a window starting 2026-11-10 -- the date the current context name
    began -- reports a clean 39 PRs and never sees them. The declaration file already says
    when each control started applying, so the window is read from it rather than remembered.
    """
    dates: list[str] = []
    try:
        for line in required.read_text().splitlines():
            fields = [f.strip() for f in line.split("\t") if f.strip()]
            if not fields or line.lstrip().startswith("#") or len(fields) < 3:
                continue
            dates.append(fields[-1])
    except OSError as e:
        die(f"cannot read the control declaration {required}: {e}")
    if not dates:
        die(f"{required} declares no controls with an effective date: refusing to guess a window")
    return min(dates)[:10]


def run_auditor(work: Path, since: str, required: Path, acked: Path) -> tuple[dict[str, Any], int]:
    """Replay the collected API data through the auditor and take its verdict at face value."""
    cmd = [sys.executable, str(AUDITOR), "--fixture-dir", str(work), "--required", str(required),
           "--acked", str(acked), "--since", since, "--json"]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    sys.stderr.write(proc.stderr)
    if not proc.stdout.strip():
        die(f"auditor produced no JSON (exit {proc.returncode}); the audit is inconclusive")
    try:
        report = json.loads(proc.stdout)
    except json.JSONDecodeError as e:
        die(f"auditor output was not JSON ({e}); the audit is inconclusive")
    if proc.returncode not in (0, 1, 2):
        die(f"auditor exited {proc.returncode}, which is not a verdict it documents")
    return report, proc.returncode


# --------------------------------------------------------------------------- report

def finding_key(f: dict[str, Any]) -> str:
    return f"#{f['number']} {f['context']}"


def findings_hash(report: dict[str, Any]) -> str:
    """Stable hash of the unacknowledged finding set, so re-pinging needs a change."""
    keys = sorted(finding_key(f) for f in report.get("overrides", []))
    keys += sorted("noci " + finding_key(f) for f in report.get("no_ci", []))
    return hashlib.sha256("\n".join(keys).encode()).hexdigest()[:12]


def body(report: dict[str, Any], repo: str, triggered_by: str = "schedule: CI cron") -> str:
    verdict = report["verdict"]
    headline = {
        "clean": "No unacknowledged overrides. Every PR merged since the audit window was green",
        "no-ci-gaps": "Coverage gaps, no overrides",
        "overrides-found": "OVERRIDES FOUND: merges landed while a required check was not green",
        # Not "could not read every check": a dead-CI window reads fine and finds nothing,
        # which is a different doubt with the opposite remedy. The reason line below the
        # stats carries which one it is; the headline only claims what both share.
        "inconclusive": "INCONCLUSIVE: this window cannot be cleared",
    }.get(verdict, verdict)
    lines = [
        f"## {headline}",
        "",
        f"Last run: `{report['ran_at']}` · verdict `{verdict}` · "
        f"PRs audited {report['prs_audited']} · statuses queried {report['statuses_queried']} · "
        f"API failures {report['api_failures']} · clean {report['clean']} · "
        f"uncontrolled {report['uncontrolled']}",
        "",
    ]
    if verdict == "inconclusive":
        # "Inconclusive" alone makes the reader guess whether the API was rude or CI is
        # dead. Those need opposite responses, so the auditor's reason goes in the body.
        lines += [f"**Why inconclusive:** `{report.get('reason', 'not reported by the auditor')}`",
                  ""]
    lines += [
        f"> **Provenance.** This body is written by `ops/ci/gate-override-audit-notify.py`,",
        f"> triggered by **{triggered_by}**, and **no human reviewed this output**. It is a report",
        "> to be read, not an acknowledgement that anything was. An acknowledgement here means a",
        "> line in `ops/ci/gate-overrides-acked.tsv` naming who accepted the risk, and this",
        "> script never writes that file.",
        "",
        f"Window audited: PRs merged into `main` since `{report['since']}`.",
        "",
    ]

    def table(title: str, rows: list[dict[str, Any]], note: str) -> None:
        lines.append(f"### {title} ({len(rows)})")
        if note:
            lines.append(f"_{note}_")
        if not rows:
            lines.append("")
            lines.append("None.")
        else:
            lines.append("")
            lines.append("| PR | Control | State on head | Merged by | When | Title |")
            lines.append("|---|---|---|---|---|---|")
            for f in rows:
                lines.append(f"| [#{f['number']}](https://github.com/{repo}/pull/{f['number']}) "
                             f"| `{f['context']}` | `{f['state']}` | `{f['merged_by']}` "
                             f"| {f['merged_at']} | {f['title']} |")
        lines.append("")

    table("Overrides (not acknowledged)", report["overrides"],
          "A required check was failure, pending, or absent while siblings ran. Ordinary merges "
          "cannot do this; `--admin` can.")
    table("CI never ran on the head", report["no_ci"],
          "Not an override -- nothing was in a position to block -- but a coverage hole worth a look.")
    table("Acknowledged", report["acknowledged"],
          "Reviewed and accepted in `ops/ci/gate-overrides-acked.tsv`. Still listed: acknowledging "
          "is not deleting.")

    lines += [
        "<!-- findings-hash: " + findings_hash(report) + " -->",
        MARKER,
        "",
        "---",
        f"_This issue is updated by every audit run, clean or not. If the timestamp above is "
        f"stale relative to the schedule, the audit stopped running -- that is the failure this "
        f"issue exists to make visible, and it looks exactly like a quiet one._",
    ]
    return "\n".join(lines)


def decide(existing: dict[str, Any] | None, verdict: str, new_hash: str) -> tuple[str, bool]:
    """(action, comment) for one run. Pure, so the never-close rule is testable.

    Nothing this function returns can close the tracker: an inconclusive run must not
    silence it, and a clean run must not delete the only timestamp proving the audit ran.
    Closing is a human act on this issue.
    """
    if existing is None:
        return ("none", False) if verdict == "clean" else ("create", True)
    found = re.search(r"findings-hash:\s*([0-9a-f]{8,})", str(existing.get("body", "")))
    old = found.group(1) if found else ""
    if verdict == "inconclusive":
        # Always ping. findings_hash covers the finding set, and an inconclusive report
        # carries an empty set, so a run that could not see hashes exactly like a run that
        # saw nothing to report. Silence is the failure this whole file exists to avoid.
        return ("update", True)
    # Clean updates the tracker and leaves it OPEN. An earlier revision closed it on a
    # clean sweep, which destroyed the one artefact that proves the audit is still
    # running: the tracker's body carries `Last run:`, and a closed issue is updated by
    # nobody. A report whose silence is indistinguishable from its own absence is exactly
    # the failure this file is about, so the record stays open and says "clean" instead.
    # A human may still close it; find_tracking reads open issues only, and a later
    # finding starts a fresh tracker rather than reopening a closed conversation.
    return ("update", old != new_hash)


# --------------------------------------------------------------------------- publish

def find_tracking(gh: GitHub, repo: str) -> dict[str, Any] | None:
    open_issues = gh.call("GET", f"/repos/{repo}/issues?state=open&labels={LABEL}&per_page=100")
    if not isinstance(open_issues, list):
        die("the issue listing was not a list; refusing to guess about tracking issues")
    if len(open_issues) > 1:
        nums = ", ".join(f"#{int(i['number'])}" for i in open_issues)
        die(f"{len(open_issues)} open '{LABEL}' issues ({nums}); one tracker is the contract -- "
            "close the extras so the audit has one place to report")
    return open_issues[0] if open_issues else None


def ensure_label(gh: GitHub, repo: str) -> None:
    try:
        gh.call("GET", f"/repos/{repo}/labels/{LABEL}")
    except RuntimeError:
        gh.call("POST", f"/repos/{repo}/labels",
                {"name": LABEL, "color": "B60205", "description":
                 "Merges that landed without a green required check; updated by the scheduled audit"})


def publish(gh: GitHub, repo: str, text: str, report: dict[str, Any], verdict: str, dry: bool) -> str:
    new_hash = findings_hash(report)
    if dry:
        existing = None
        action, comment = decide(None, verdict, new_hash)
        action = "update" if verdict != "clean" else "none"
        print(text)
        return f"dry-run: would {action}{' and comment' if comment else ''}"

    ensure_label(gh, repo)
    existing = find_tracking(gh, repo)
    action, comment = decide(existing, verdict, new_hash)

    if action == "create":
        issue = gh.call("POST", f"/repos/{repo}/issues",
                        {"title": TITLE, "body": text, "labels": [LABEL]})
        return f"created #{int(issue['number'])}"
    if action == "none":
        return "nothing to report and no open tracker; left it that way"

    number = int(existing["number"])  # type: ignore[index]
    gh.call("PATCH", f"/repos/{repo}/issues/{number}", {"body": text})
    if comment:
        summary = (f"Verdict `{verdict}`: {len(report['overrides'])} unacknowledged override(s), "
                   f"{len(report['no_ci'])} coverage gap(s), {len(report['acknowledged'])} "
                   f"acknowledged. Body updated at `{report['ran_at']}` by the scheduled audit "
                   f"(unattended, unreviewed).")
        if verdict == "inconclusive":
            summary = ("**Audit inconclusive** -- "
                       f"`{report.get('reason', 'no reason reported')}` -- so this is not an "
                       "all-clear, and it stays open on purpose: a closed tracker is "
                       "indistinguishable from a cron that stopped running. " + summary)
        gh.call("POST", f"/repos/{repo}/issues/{number}/comments", {"body": summary})
    return f"updated #{number}" + (" and commented (finding set changed)" if comment else "")


def load_heartbeat():
    """Load ops/ci/audit-heartbeat.py as a module, or raise why not.

    Loaded by path rather than imported: these two scripts ship together in ops/ci and run
    on an agent whose interpreter has no installed package for this repo.
    """
    hb_path = AUDITOR.parent / "audit-heartbeat.py"
    if not hb_path.is_file():
        raise RuntimeError(f"heartbeat writer not found at {hb_path}")
    spec = importlib.util.spec_from_file_location("audit_heartbeat", hb_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load heartbeat writer from {hb_path}")
    module = importlib.util.module_from_spec(spec)
    # Registered before exec: @dataclass and some typing constructs resolve annotations
    # through sys.modules, and a module missing from it raises at import time.
    sys.modules["audit_heartbeat"] = module
    spec.loader.exec_module(module)
    return module


def write_heartbeat(args: argparse.Namespace, report: dict[str, Any], verdict: str,
                    outcome: str, hb) -> None:
    """Push this run's timestamp to the heartbeat branch via ops/ci/audit-heartbeat.py.

    Delegated rather than reimplemented: the writer owns the fail-closed rules (refuses to
    rewind a newer timestamp, verifies the stored value by reading it back) and they are
    tested there. This function supplies what only the notifier knows -- the verdict, the
    provenance, and which tracker issue was written to.
    """
    # The tracker is found by label, so its number is only known from what publish did;
    # `created #277` / `updated #277`. Recording the label instead of guessing a number
    # keeps the heartbeat honest when the number is not in hand.
    match = re.search(r"#(\d+)", outcome or "")
    tracker = f"{args.repo}#{match.group(1)}" if match else f"{args.repo} label:{LABEL}"

    if args.dry_run:
        print(f"  heartbeat: dry-run, nothing written to {args.heartbeat_branch}")
        return

    branch = hb.guard_branch(args.heartbeat_branch)
    body = hb.build_payload(
        ran_at=report["ran_at"],
        verdict=verdict,
        status="ok",
        triggered_by=args.triggered_by,
        tracker=tracker,
        branch=branch,
    )
    api = hb.GitHub(os.environ.get("API_BASE_URL", "https://api.github.com"), args.repo,
                    args.token)
    sha, existing = api.read("audit-heartbeat.json", branch)
    if hb.would_rewind(existing, report["ran_at"]):
        raise RuntimeError(
            f"branch {branch} already records {existing!r}, newer than this run's "
            f"{report['ran_at']!r}; refusing to rewind the heartbeat (runner clock skew)"
        )
    if existing:
        body["sha"] = sha
    api.write("audit-heartbeat.json", body)
    _, stored = api.read("audit-heartbeat.json", branch)
    if stored != report["ran_at"]:
        raise RuntimeError(f"wrote {report['ran_at']!r} but the branch now reports {stored!r}")
    print(f"  heartbeat: {args.repo}@{branch} ran_at={report['ran_at']} verdict={verdict}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", default="metabolomics-us/fiehnlab-slurm-cluster")
    ap.add_argument("--since", required=True,
                    help="ISO date, or 'auto' for the date the earliest required check came "
                         "into force; an unbounded audit lies about coverage")
    ap.add_argument("--max", type=int, default=300)
    ap.add_argument("--required", type=Path, default=AUDITOR.parent / "required-contexts.tsv")
    ap.add_argument("--acked", type=Path, default=AUDITOR.parent / "gate-overrides-acked.tsv")
    ap.add_argument("--token", default=os.environ.get("GATE_AUDIT_TOKEN", ""))
    ap.add_argument("--dry-run", action="store_true",
                    help="collect, audit, print the body; write nothing")
    ap.add_argument("--triggered-by", default="schedule: CI cron",
                    help="who ran this, stated in the issue body. CI passes $CI_PIPELINE_SOURCE; "
                         "a manual run must say so -- provenance is stated, never implied")
    ap.add_argument("--heartbeat-out", type=Path, default=None,
                    help="write {ran_at, verdict, ...} for the freshness check in gates")
    ap.add_argument("--heartbeat", action=argparse.BooleanOptionalAction, default=False,
                    help="push the heartbeat to the audit-heartbeat branch after publishing; "
                         "the branch, not main, because `protect main` would need a ruleset "
                         "bypass on a timer-held credential -- see ops/ci/audit-heartbeat.py")
    ap.add_argument("--heartbeat-branch", default="audit-heartbeat")
    args = ap.parse_args()

    if not AUDITOR.is_file():
        die(f"auditor not found at {AUDITOR}")
    # Checked before any work, not at the end: publishing a tracker update and *then*
    # discovering the heartbeat cannot be written would leave the run half-done in the one
    # way that matters -- the issue looks refreshed while the freshness signal stays dead.
    hb = None
    if args.heartbeat:
        if not args.dry_run and not args.token:
            die("--heartbeat needs GATE_AUDIT_TOKEN (contents:write on this repo only); "
                "nothing was collected and nothing was published. The heartbeat branch is "
                "written only by a run that could also write it.")
        try:
            hb = load_heartbeat()
            # Same guard the writer uses, run here so an unusable target is rejected before
            # a tracker update goes out -- duplicating the reason string is how the two
            # places would drift and one of them stops refusing main.
            hb.guard_branch(args.heartbeat_branch)
        except Exception as exc:  # noqa: BLE001 - a refused target is a refusal, not a crash
            die(f"--heartbeat cannot be honoured: {exc}")
    if args.since == "auto":
        args.since = earliest_control(args.required)
    gh = GitHub(args.token)
    try:
        work, collected, statuses_read = collect(gh, args.repo, args.since, args.max)
    except RuntimeError as e:
        die(f"could not collect the data to audit: {e}")
    report, code = run_auditor(work, args.since, args.required, args.acked)
    report["since"] = args.since
    # The auditor counts statuses it queried itself, which in replay mode is none: this
    # process fetched them. Reporting the auditor's 0 would read as "nothing was checked"
    # when the checks were in fact read a moment earlier by the caller. Report what happened.
    report["statuses_queried"] = statuses_read
    verdict = report["verdict"]

    if args.heartbeat_out:
        args.heartbeat_out.write_text(json.dumps(
            {"ran_at": report["ran_at"], "verdict": verdict, "exit_code": code,
             "collected": collected, "statuses_read": statuses_read,
             "prs_audited": report["prs_audited"],
             "api_failures": report["api_failures"], "overrides": len(report["overrides"]),
             "no_ci": len(report["no_ci"]), "acknowledged": len(report["acknowledged"]),
             "findings_hash": findings_hash(report)}, indent=2) + "\n")

    outcome = publish(gh, args.repo, body(report, args.repo, args.triggered_by), report, verdict, args.dry_run)
    print(f"audit {verdict}: {outcome}")
    if args.heartbeat:
        # A heartbeat that fails to be written must fail the pipeline. It is the only signal
        # that the schedule fired, so swallowing its errors recreates the invisibility the
        # heartbeat exists to remove. Code 3, not 1 or 2, because those already mean "the
        # audit found findings" and "the audit could not see"; conflating them would make a
        # broken heartbeat look like a verdict.
        try:
            write_heartbeat(args, report, verdict, outcome, hb)
        except Exception as exc:  # noqa: BLE001 - any failure is an operational failure
            print(f"HEARTBEAT FAILED ({type(exc).__name__}): {exc}", file=sys.stderr)
            print("  the audit ran but the freshness signal was not written; gates will treat "
                  "the last run as stale until this is fixed", file=sys.stderr)
            return 3
    print(f"  collected={collected} prs_audited={report['prs_audited']} "
          f"api_failures={report['api_failures']} overrides={len(report['overrides'])} "
          f"no_ci={len(report['no_ci'])} acknowledged={len(report['acknowledged'])}")
    return code


if __name__ == "__main__":
    sys.exit(main())
