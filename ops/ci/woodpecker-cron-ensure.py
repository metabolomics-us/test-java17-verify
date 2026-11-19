#!/usr/bin/env python3
"""Make the Woodpecker scheduler hold what this repository declares, or say why not.

WHY THIS EXISTS. `.woodpecker/audit.yml` -- the scheduled gate-override audit -- was
reviewed, merged, and is green in the UI. It has never run. The reason is not in git: a
Woodpecker cron is a row in the server's database, added by a person in a browser, and when
it is missing the repository still looks complete. `ops/ci/scheduled-jobs.tsv` declares the
schedule in text, and this script makes the server agree with it or explains the gap in a
line of output. It is the difference between "the workflow exists" and "the workflow runs".

WHAT IT DOES NOT DO. It never deletes a schedule. A cron that exists but is not declared
(`stray` in the plan) is reported and left alone: something added by hand during an incident
may be load-bearing, and removing a schedule is a decision this script is not permitted to
make unasked. It also does not create repo secrets -- `gate_audit_token` is a credential only
an operator can mint, and a script that could invent credentials would defeat the point of
scoping them.

THE API, AS READ FROM THE SERVER'S OWN SOURCE (woodpecker v3.20.1, the version answering
https://ci.metabolomics.us/api/version):

    GET    /api/repos/{repo}/cron            list        (requires push permission)
    POST   /api/repos/{repo}/cron            create      body: {name, schedule, branch, ...}
    PATCH  /api/repos/{repo}/cron/{name}     update      body: {schedule, branch, enabled}

The field is `schedule`, not `scheduler` -- `server/model/cron.go` validates `name` and
`schedule` and rejects a body without them, so a plausible-looking guess returns 400 and a
400 from a script run by hand at a terminal becomes "the cron is broken again". Routes are
from `server/router/api.go`, which gates them behind `session.MustPush`: this needs a token
for an account with push access, not necessarily an admin, which is the smaller grant.

SAFETY. The default mode is a plan that performs no I/O at all -- it prints what it would do
and exits 0, so it is safe in front of a production scheduler and safe to run with no token.
Writes require `--apply`, which requires WOODPECKER_TOKEN and re-reads the list afterwards to
confirm the server now matches; "the POST returned 200" is not treated as proof. A token is
redacted from every string this script prints, including a server error body that echoes it.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

# ops/ci/woodpecker-cron-ensure.py -> repo root is three levels up, not two.
REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_DECLARATION = REPO_ROOT / "ops" / "ci" / "scheduled-jobs.tsv"
DEFAULT_SERVER = "https://ci.metabolomics.us"
DEFAULT_REPO = "metabolomics-us/fiehnlab-slurm-cluster"
EXIT_FAIL = 2


class Fatal(Exception):
    """A reason to stop that is the script's answer, not a crash."""


@dataclass(frozen=True)
class Job:
    """One declared schedule."""

    name: str
    schedule: str
    branch: str
    workflow: str


@dataclass
class Action:
    """What the server would have to change for one declared (or undeclared) cron."""

    name: str
    action: str  # create | noop | patch | stray
    reason: str
    method: str = ""
    path: str = ""
    body: dict = field(default_factory=dict)


def redact(text: str, secret: str) -> str:
    """Strip a bearer token from anything about to be printed.

    The server can echo the offending value back in an error body, and an operator pastes
    terminal output into issues. Redacting at the print boundary means the leak has to go
    through this function rather than around it.
    """
    if not secret:
        return text
    return text.replace(secret, "REDACTED")


def parse_declaration(path: Path) -> list[Job]:
    """Read the tab-separated declaration, failing on the line number that is wrong.

    Malformed input is fatal rather than skipped. A silently-dropped row is this script's
    own version of the bug it exists to fix: a schedule that is declared in a file nobody
    can parse is exactly a schedule that does not exist.
    """
    if not path.is_file():
        raise Fatal(f"declaration not readable: {path}")
    jobs: list[Job] = []
    seen: dict[str, int] = {}
    for lineno, raw in enumerate(path.read_text().splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        cols = [c.strip() for c in raw.split("\t")]
        if len(cols) < 4:
            raise Fatal(
                f"{path}:{lineno}: expected 4 TAB-separated columns "
                f"(name, schedule, branch, workflow), got {len(cols)}: {raw!r}",
            )
        name, schedule, branch, workflow = cols[:4]
        if not name:
            raise Fatal(f"{path}:{lineno}: empty cron name")
        if not schedule:
            raise Fatal(
                f"{path}:{lineno}: cron {name!r} has an empty schedule; "
                "an entry with no schedule is not a scheduled job",
            )
        if name in seen:
            raise Fatal(
                f"{path}:{lineno}: cron name {name!r} declared twice "
                f"(also line {seen[name]}); two schedules for one name means the last "
                "line silently wins, which is the failure mode this file prevents",
            )
        seen[name] = lineno
        jobs.append(Job(name, schedule, branch, workflow))
    return jobs


def cron_events_in_workflow(path: Path) -> list[str]:
    """Return the trigger events a workflow file declares under `when:`.

    Uses the same YAML library the repo's other harnesses use, and fails closed if it is
    absent: falling back to a substring scan would report "cron" for a file that merely
    mentions the word in a comment, and this function exists to refuse that exact lie.
    """
    try:
        import yaml  # type: ignore
    except ImportError as exc:  # pragma: no cover - environment problem, not logic
        raise Fatal(
            f"cannot check triggers in {path}: PyYAML is not importable ({exc}); "
            "a substring scan would match the word 'cron' in comments, which is the "
            "false positive this check exists to prevent",
        )
    try:
        doc = yaml.safe_load(path.read_text())
    except Exception as exc:  # a workflow that will not parse will not run either
        raise Fatal(f"{path}: cannot parse as YAML: {exc}")
    events: list[str] = []
    blocks = doc.get("when") if isinstance(doc, dict) else None
    if isinstance(blocks, dict):
        blocks = [blocks]
    for block in blocks or []:
        if not isinstance(block, dict):
            continue
        ev = block.get("event")
        if isinstance(ev, str):
            events.append(ev)
        elif isinstance(ev, list):
            events.extend(str(e) for e in ev)
    return events


def check_triggers(jobs: list[Job], root: Path = REPO_ROOT) -> list[str]:
    """Return human-readable problems; empty means every cron would actually fire."""
    problems: list[str] = []
    for job in jobs:
        wf = root / job.workflow
        if not wf.is_file():
            problems.append(
                f"{job.name}: workflow {job.workflow} does not exist -- the cron would "
                "trigger an event that matches no workflow"
            )
            continue
        events = cron_events_in_workflow(wf)
        if "cron" not in events:
            seen = ", ".join(events) or "none declared"
            problems.append(
                f"{job.name}: {job.workflow} does not trigger on cron "
                f"(events seen: {seen}) -- the cron would fire nothing, forever, and report "
                "success"
            )
    return problems


def plan(jobs: list[Job], have: list[dict]) -> list[Action]:
    """Diff declared jobs against what the server currently holds.

    Comparison is on the schedule string as written. `@daily` and `0 0 * * *` fire at the
    same instant, but normalising them would let this file misreport the server's contents
    and quietly re-point a schedule somebody chose deliberately; showing the difference is
    cheaper than being sure.

    `enabled` is part of the comparison because a disabled cron with the right schedule
    exists without ever running -- "the entry is there" is not "the job runs".
    """
    have_by_name = {str(h.get("name", "")): h for h in have}
    actions: list[Action] = []
    for job in jobs:
        current = have_by_name.get(job.name)
        if current is None:
            actions.append(
                Action(
                    job.name,
                    "create",
                    f"missing on the server; would POST schedule={job.schedule} "
                    f"branch={job.branch}",
                    method="POST",
                    path=f"/api/repos/{{repo}}/cron",
                    body={"name": job.name, "schedule": job.schedule, "branch": job.branch},
                )
            )
            continue
        diffs: list[str] = []
        if str(current.get("schedule", "")) != job.schedule:
            diffs.append(f"schedule {current.get('schedule')!r} != {job.schedule!r}")
        if str(current.get("branch", "")) != job.branch:
            diffs.append(f"branch {current.get('branch')!r} != {job.branch!r}")
        # Absent `enabled` is treated as enabled: the field preset in the server's own
        # PostCron is true, so a list response that omits it must not read as drift.
        if current.get("enabled", True) is False:
            diffs.append("disabled on the server")
        if diffs:
            actions.append(
                Action(
                    job.name,
                    "patch",
                    "; ".join(diffs),
                    method="PATCH",
                    path=f"/api/repos/{{repo}}/cron/{job.name}",
                    body={"schedule": job.schedule, "branch": job.branch, "enabled": True},
                )
            )
        else:
            actions.append(Action(job.name, "noop", "matches the declaration"))
    declared = {j.name for j in jobs}
    for h in have:
        name = str(h.get("name", ""))
        if name in declared:
            continue
        state = "disabled" if h.get("enabled", True) is False else "enabled"
        actions.append(
            Action(
                name,
                "stray",
                f"on the server ({h.get('schedule')!r}, {state}) but not declared in "
                "ops/ci/scheduled-jobs.tsv; reported, never deleted here",
            )
        )
    return actions


class Client:
    """Minimal Woodpecker API client over stdlib, with the token kept out of output."""

    def __init__(self, server: str, repo: str, token: str) -> None:
        self.server = server.rstrip("/")
        self.repo = repo
        self.token = token

    def _request(self, method: str, path: str, body: dict | None = None) -> tuple[int, str]:
        url = path.replace("{repo}", self.repo)
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(
            self.server + url,
            data=data,
            method=method,
            headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "application/json",
                "Content-Type": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:  # noqa: S310 - fixed host
                return resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", "replace")[:400]
            raise RuntimeError(
                redact(f"{method} {url} -> HTTP {exc.code}: {detail.strip()}", self.token)
            ) from exc
        except (urllib.error.URLError, TimeoutError) as exc:
            raise RuntimeError(
                redact(f"{method} {url} -> cannot reach {self.server}: {exc.reason}", self.token)
            ) from exc

    def list_crons(self) -> list[dict]:
        status, body = self._request("GET", "/api/repos/{repo}/cron")
        if status != 200:
            raise RuntimeError(f"GET cron list -> unexpected HTTP {status}")
        try:
            parsed = json.loads(body)
        except json.JSONDecodeError as exc:
            # A 200 that is not JSON usually means a proxy served the web UI instead of the
            # API (this server does exactly that for unauthenticated paths). Saying "not
            # JSON" is how that gets noticed instead of looking like "no crons configured".
            raise RuntimeError(
                f"cron list is not JSON ({exc}); got {body[:80]!r} -- this server serves "
                "the SPA for unknown or unauthenticated paths, so an empty-looking answer "
                "is a routing or authentication problem, not an empty schedule list"
            ) from exc
        if not isinstance(parsed, list):
            raise RuntimeError(f"cron list is not a JSON array: {type(parsed).__name__}")
        return parsed

    def apply_action(self, action: Action) -> None:
        if action.method == "POST":
            self._request("POST", action.path, action.body)
        elif action.method == "PATCH":
            self._request("PATCH", action.path, action.body)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--declaration", default=str(DEFAULT_DECLARATION))
    ap.add_argument("--server", default=os.environ.get("WOODPECKER_URL", DEFAULT_SERVER))
    ap.add_argument("--repo", default=os.environ.get("CI_REPO", DEFAULT_REPO))
    ap.add_argument(
        "--apply",
        action="store_true",
        help="actually change the scheduler; without this flag nothing is contacted",
    )
    ap.add_argument(
        "--check-triggers",
        action="store_true",
        help="verify each declared cron names a workflow that triggers on cron, then exit",
    )
    args = ap.parse_args(argv)

    try:
        jobs = parse_declaration(Path(args.declaration))
    except Fatal as exc:
        print(f"cron declaration is not usable: {exc}", file=sys.stderr)
        return EXIT_FAIL
    if not jobs:
        print(f"{args.declaration} declares no jobs; nothing is scheduled", file=sys.stderr)
        return EXIT_FAIL

    if args.check_triggers:
        problems = check_triggers(jobs)
        for problem in problems:
            print(f"cron declaration is not usable: {problem}", file=sys.stderr)
        if problems:
            return EXIT_FAIL
        print(
            f"{len(jobs)} declared cron(s), each naming a workflow that triggers on cron",
            file=sys.stderr,
        )
        return 0

    if not args.apply:
        # Plan mode with no server contact: the shape of the declaration is all it can
        # honestly assert. Once a token is present it is more useful to run --apply --dry-run
        # against the live list, which is what `--apply` below prints before it writes.
        problems = check_triggers(jobs)
        for problem in problems:
            print(f"cron declaration is not usable: {problem}", file=sys.stderr)
        if problems:
            return EXIT_FAIL
        print(f"dry-run (no server contact): {len(jobs)} cron(s) declared in "
              f"{args.declaration}")
        for job in jobs:
            print(f"  {job.name}: schedule={job.schedule} branch={job.branch} "
                  f"workflow={job.workflow}")
        print("  pass --apply to compare against the scheduler and reconcile it")
        return 0

    token = os.environ.get("WOODPECKER_TOKEN", "").strip()
    if not token:
        # Checked before any socket is opened, so a missing credential never turns into a
        # confusing timeout on the way to the server.
        print(
            f"cannot reach {args.server} to reconcile crons: WOODPECKER_TOKEN is unset. "
            "It needs an account with push access to "
            f"{args.repo} (the server gates /cron behind MustPush).",
            file=sys.stderr,
        )
        return EXIT_FAIL

    client = Client(args.server, args.repo, token)
    try:
        problems = check_triggers(jobs)
        if problems:
            for problem in problems:
                print(f"cron declaration is not usable: {problem}", file=sys.stderr)
            return EXIT_FAIL
        have = client.list_crons()
        actions = plan(jobs, have)
        for action in actions:
            print(f"{action.action:7} {action.name}: {action.reason}")
        writes = [a for a in actions if a.action in ("create", "patch")]
        for action in writes:
            client.apply_action(action)
            print(f"applied {action.method} {action.name}")
        after = plan(jobs, client.list_crons())
        still = [a for a in after if a.action in ("create", "patch")]
        if still:
            for action in still:
                print(f"  still off: {action.name}: {action.reason}", file=sys.stderr)
            print("the scheduler did not end up matching the declaration", file=sys.stderr)
            return EXIT_FAIL
        strays = [a.name for a in after if a.action == "stray"]
        if strays:
            print(f"NOTE: undeclared schedules left alone: {', '.join(strays)}")
        print(f"scheduler matches {args.declaration} "
              f"({len(jobs)} declared, {len(writes)} changed)")
        return 0
    except (RuntimeError, Fatal) as exc:
        print(redact(f"cron reconcile failed: {exc}", token), file=sys.stderr)
        return EXIT_FAIL


if __name__ == "__main__":
    sys.exit(main())
