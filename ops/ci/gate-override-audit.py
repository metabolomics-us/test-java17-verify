#!/usr/bin/env python3
"""gate-override-audit.py — find merges that landed on main over a red CI gate.

WHY THIS EXISTS. Both rulesets on main carry bypass_actors
[OrganizationAdmin, RepositoryRole] with bypass_mode=pull_request, by operator
decision on 2026-11-17 (docs/runbooks/secret-scanning.md). An ordinary merge still
cannot land with a failing scan, but `gh pr merge --admin` can, and the override is
allowed because a Woodpecker outage must not be able to freeze the fix for the
outage. That trade buys availability by giving up prevention on one path, so the
control is only as good as the ability to notice afterwards: a skipped secret scan
has to be findable by anyone, from the API alone.

It is findable, because Woodpecker posts its PR check onto the PR's HEAD commit and
GitHub keeps that status after the merge. `merged_by` names the person. So the
invariant is: for every PR merged into main while a control was in force, the
control's context on that PR's head commit is `success`. Anything else means the
merge went in over the gate.

WHEN A CONTROL WAS IN FORCE IS DATA, NOT A GUESS. The first version of this tool
hard-coded today's context names and flagged 86 of 52 historical PRs, every one of
them fiction: `ci/woodpecker/pr/secrets` was only added on 2026-11-17 (cc0409f),
and before `.woodpecker/gates.yml` (2026-11-10, 415b4ef) the check was named
`ci/woodpecker/pr/woodpecker`, because the context is derived from the workflow file
path. An audit that cries wolf about the past is worse than no audit: the one real
override in the history gets buried in 86 false ones and nobody reads the output.
So required-contexts.tsv declares, per control, which context name applied from
which date, with the evidence for each date in a comment. A control with no
applicable row at a merge's timestamp is reported as `uncontrolled`, never as an
override.

`absent` is the state people miss, and it is split in two:
  * failure / pending          -- it ran and said no, or had not reported at merge.
  * absent, CI ran on the head -- the required check is missing while sibling
    ci/woodpecker/* checks are present. A required status check that never reports
    BLOCKS an ordinary merge, so a merge that happened anyway was an override.
  * absent, no ci/woodpecker/* at all on the head -- CI never ran on that commit.
    Reported as no-ci, because "the check that should have stopped it does not
    exist here" is a different problem from "someone walked past it", and conflating
    them hides both.

Acknowledged overrides (reviewed, benign, written down) live in a TSV so the audit
stays actionable instead of going permanently red; they are still printed, because
acknowledging is not deleting.

FAIL CLOSED, PROOF OF RUN. A missing gh, a refused token, an unparsable declaration
or a malformed ack line exits non-zero, because "no findings" and "could not look"
must never share an exit code -- the failure mode already filed here for drift
checks (#219). Every run prints what it examined.

NO CREDENTIALS. Live mode shells out to `gh`, which owns its token. Nothing here
reads, writes or prints a token.

OFFLINE MODE. --fixture-dir replays captured GitHub API output (pulls.json plus
statuses/<head-sha>.json), the same convention as
scripts/fixtures/woodpecker-options-*.json; scripts/test-gate-override-audit.sh
drives it. Fixtures are API response shapes, not stand-ins for objects the program
pretends to talk to.

USAGE
    ops/ci/gate-override-audit.py --repo metabolomics-us/fiehnlab-slurm-cluster \
        --since 2026-11-10 [--acked ops/ci/gate-overrides-acked.tsv] [--json]
    ops/ci/gate-override-audit.py --fixture-dir DIR --required FILE [--acked FILE]
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
DEFAULT_REQUIRED = REPO_ROOT / "ops" / "ci" / "required-contexts.tsv"
CI_PREFIX = "ci/woodpecker/"

# All-zero coverage needs at least this many audited heads before it flips the verdict.
# "All of N" with N=1 is a coin flip and N=2 could be two unrelated docs branches; below
# three the signal is too weak to call the pipeline dead, and the ordinary no-ci-gaps
# reading stands. The threshold is a FRACTION of what was examined, never a bare count,
# so it cannot drift with the size of the audit window.
ALL_ZERO_MIN = 3


@dataclass(frozen=True)
class Control:
    purpose: str      # e.g. "secret scan"
    context: str      # e.g. "ci/woodpecker/pr/secrets"
    from_date: str    # inclusive, YYYY-MM-DD


@dataclass
class Finding:
    number: int
    purpose: str
    context: str
    state: str
    merged_by: str
    merged_at: str
    head: str
    title: str


@dataclass
class Audit:
    overrides: list[Finding] = field(default_factory=list)
    no_ci: list[Finding] = field(default_factory=list)
    acknowledged: list[Finding] = field(default_factory=list)
    clean: int = 0
    uncontrolled: int = 0
    api_failures: int = 0
    prs_audited: int = 0
    statuses_queried: int = 0
    # Heads WITH at least one ci/woodpecker/* status vs heads with none, counted
    # separately from the finding lists: an acknowledged no-CI gap leaves no_ci, and the
    # all-zero question is about what ran, not about what is still unreviewed.
    heads_ci_ran: int = 0
    heads_zero_ci: int = 0


def die(msg: str) -> None:
    print(f"AUDIT INCONCLUSIVE: {msg}", file=sys.stderr)
    raise SystemExit(2)


def gh_api(path: str) -> Any:
    proc = subprocess.run(["gh", "api", path], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        detail = (proc.stderr or "").strip().splitlines()
        raise RuntimeError(detail[0] if detail else f"gh api {path} exit {proc.returncode}")
    return json.loads(proc.stdout)


def load_controls(path: Path) -> list[Control]:
    """purpose<TAB>context<TAB>from-date, '#' comments and blanks ignored.

    Malformed lines are fatal. A silently skipped row is a control that stops being
    audited with no signal at all -- which is precisely how a ruleset rename would
    turn the audit off while still printing verdict=clean.
    """
    if not path.is_file():
        die(f"required-contexts declaration {path} is missing (the audit cannot guess when controls began)")
    controls: list[Control] = []
    for n, line in enumerate(path.read_text().splitlines(), 1):
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        parts = [p.strip() for p in line.split("\t")]
        if len(parts) != 3 or not parts[1] or not parts[2]:
            die(f"{path}:{n} is not 'purpose<TAB>context<TAB>YYYY-MM-DD': {s[:70]!r}")
        controls.append(Control(parts[0], parts[1], normalize_ts(parts[2], f"{path}:{n}")))
    if not controls:
        die(f"{path} declares no controls; an audit with nothing to check must not report clean")
    return controls


def load_acked(path: Path | None) -> set[tuple[str, str]]:
    """(PR number as STRING, context) pairs. Keys are strings on both sides on
    purpose: a PR number parsed from a TSV and one parsed from the API are different
    Python types, and comparing them silently never matches -- which would make every
    acknowledgement a no-op and the audit permanently red, the opposite failure from
    the one everyone worries about."""
    acked: set[tuple[str, str]] = set()
    if path is None:
        return acked
    if not path.is_file():
        die(f"--acked {path} does not exist (create it empty rather than pointing at nothing)")
    for n, line in enumerate(path.read_text().splitlines(), 1):
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        parts = s.split("\t")
        if len(parts) < 2 or not parts[0].isdigit():
            die(f"{path}:{n} is not '<PR>\\t<context>\\t[notes]': {s[:60]!r}")
        acked.add((parts[0], parts[1]))
    return acked


def normalize_ts(value: str, where: str) -> str:
    """Normalise a from-date to 'YYYY-MM-DDTHH:MM:SSZ' for string comparison.

    Full timestamps, not dates, because the evidence for these boundaries IS a
    timestamp, and truncating it invents findings. The declaration once said
    `2026-11-17` for the secret scan, whose first observed run was 21:31:32Z that
    day; every merge in the preceding 21 hours -- eight of them -- came back as
    `secrets absent`, i.e. eight fabricated overrides. A day-granularity boundary is
    only ever wrong in the direction of accusing merges that predate the control.
    """
    for fmt in ("%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%d"):
        try:
            parsed = datetime.strptime(value, fmt)
        except ValueError:
            continue
        return parsed.strftime("%Y-%m-%dT%H:%M:%SZ")
    die(f"{where} has a from-date that is neither YYYY-MM-DD nor YYYY-MM-DDTHH:MM:SSZ: {value!r}")
    return ""  # unreachable; die() exits


def applicable(controls: list[Control], when: str) -> dict[str, list[Control]]:
    """purpose -> contexts in force at `when` (an API timestamp), newest last."""
    by_purpose: dict[str, list[Control]] = {}
    for c in controls:
        if c.from_date <= when:
            by_purpose.setdefault(c.purpose, []).append(c)
    for lst in by_purpose.values():
        lst.sort(key=lambda c: c.from_date)
    return by_purpose


def merged_to_main(pr: dict[str, Any], since: str) -> bool:
    """The population the audit covers: PRs actually merged into main.

    Shared by live and fixture mode so replay exercises the live filter; an
    off-main or unmerged PR reaching classification only offline means the test
    covers a program that does not exist.
    """
    if not pr.get("merged_at"):
        return False
    if (pr.get("base") or {}).get("ref") != "main":
        return False
    if since and str(pr["merged_at"]) < since:
        return False
    return True


def list_merged_prs(repo: str, since: str, cap: int) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    page = 1
    while len(out) < cap:
        batch = gh_api(f"repos/{repo}/pulls?state=closed&sort=updated&direction=desc"
                       f"&per_page=100&page={page}")
        if not isinstance(batch, list):
            raise RuntimeError("unexpected shape from repos/.../pulls")
        if not batch:
            break
        for pr in batch:
            if not pr.get("merged_at"):
                continue  # closed without merging: keep scanning, it is not a merge
            if str(pr.get("updated", pr["merged_at"])) < since:
                return out  # updated desc, and updated >= merged_at: rest are older
            if merged_to_main(pr, since):
                out.append(pr)
                if len(out) >= cap:
                    return out
        page += 1
    return out


def head_status(repo: str, sha: str) -> dict[str, str]:
    data = gh_api(f"repos/{repo}/commits/{sha}/status")
    return {s["context"]: s["state"] for s in data.get("statuses", [])}


def classify(pr: dict[str, Any], st: dict[str, str], controls: list[Control],
             acked: set[tuple[str, str]], audit: Audit) -> None:
    head = str(pr["head"]["sha"])
    merged_at = str(pr.get("merged_at", ""))
    who = str((pr.get("merged_by") or {}).get("login", "?"))
    title = str(pr.get("title", ""))[:80]
    in_force = applicable(controls, normalize_ts(merged_at, f"PR {pr['number']} merged_at"))
    if not in_force:
        audit.uncontrolled += 1
        return
    ci_ran = any(ctx.startswith(CI_PREFIX) for ctx in st)
    if ci_ran:
        audit.heads_ci_ran += 1
    else:
        audit.heads_zero_ci += 1
    number = int(pr["number"])

    if not ci_ran:
        # One finding per PR, not one per control: the root cause is that nothing ran
        # on this commit, and emitting it once per control turns a coverage gap into a
        # wall of text that reads like several separate incidents.
        purpose = "CI never ran on this head (controls in force: " + ", ".join(sorted(in_force)) + ")"
        f = Finding(number, purpose, f"{CI_PREFIX}*", "no ci/woodpecker/* status on this head at all",
                    who, merged_at, head[:10], title)
        (audit.acknowledged if (str(number), f.context) in acked else audit.no_ci).append(f)
        return

    flagged = False
    for purpose, ctxs in sorted(in_force.items()):
        if any(st.get(c.context) == "success" for c in ctxs):
            continue  # satisfied under any name it ran as during a rename window
        newest = ctxs[-1]
        state = st.get(newest.context) or "absent (CI ran on this head, this check did not)"
        f = Finding(number, purpose, newest.context, state, who, merged_at, head[:10], title)
        (audit.acknowledged if (str(number), newest.context) in acked else audit.overrides).append(f)
        flagged = True
    if not flagged:
        audit.clean += 1


def fixture_load(dirn: Path) -> tuple[list[dict[str, Any]], dict[str, dict[str, str]]]:
    pulls, sdir = dirn / "pulls.json", dirn / "statuses"
    if not pulls.is_file() or not sdir.is_dir():
        die(f"fixture dir {dirn} needs pulls.json and a statuses/ directory")
    prs = json.loads(pulls.read_text())
    if not isinstance(prs, list):
        die("fixture pulls.json is not a list")
    statuses = {}
    for f in sorted(sdir.glob("*.json")):
        data = json.loads(f.read_text())
        statuses[f.stem] = {s["context"]: s["state"] for s in data.get("statuses", [])}
    return prs, statuses


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", default="metabolomics-us/fiehnlab-slurm-cluster")
    ap.add_argument("--since", default="", help="ISO date, e.g. 2026-11-10 (live mode)")
    ap.add_argument("--max", type=int, default=200, help="cap on merged PRs examined")
    ap.add_argument("--required", type=Path, default=DEFAULT_REQUIRED)
    ap.add_argument("--acked", type=Path, default=None)
    ap.add_argument("--fixture-dir", type=Path, default=None)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    audit = Audit()
    controls = load_controls(args.required)
    acked = load_acked(args.acked)

    if args.fixture_dir:
        raw, statuses = fixture_load(args.fixture_dir)
        prs: list[dict[str, Any]] = [p for p in raw if merged_to_main(p, args.since)]
    else:
        if not args.since:
            die("live mode needs --since YYYY-MM-DD: an unbounded audit lies about coverage")
        try:
            prs = list_merged_prs(args.repo, args.since, args.max)
        except (RuntimeError, json.JSONDecodeError, OSError) as e:
            die(f"could not list merged PRs: {e}")
        statuses = {}
        for pr in prs:
            sha = str(pr["head"]["sha"])
            if sha in statuses:
                continue
            try:
                statuses[sha] = head_status(args.repo, sha)
                audit.statuses_queried += 1
            except (RuntimeError, json.JSONDecodeError, OSError) as e:
                audit.api_failures += 1
                print(f"  api failure: head {sha[:10]}: {e}", file=sys.stderr)

    for pr in prs:
        audit.prs_audited += 1
        sha = str(pr["head"]["sha"])
        st = statuses.get(sha)
        if st is None:
            audit.api_failures += 1
            print(f"  no status available for #{pr['number']} head {sha[:10]}", file=sys.stderr)
            continue
        classify(pr, st, controls, acked, audit)

    # Live mode only: the pulls list can omit merged_by, and an override without a
    # name on it is half the point. Fetch detail for the reported PRs, nothing else --
    # including acknowledged ones, because an acknowledgement is the durable record of
    # who walked past the gate, and printing `merged by ?` there would discard the one
    # field the ack line exists to preserve.
    if not args.fixture_dir:
        for f in audit.overrides + audit.no_ci + audit.acknowledged:
            if f.merged_by != "?":
                continue
            try:
                detail = gh_api(f"repos/{args.repo}/pulls/{f.number}")
                f.merged_by = str((detail.get("merged_by") or {}).get("login", "?"))
            except (RuntimeError, json.JSONDecodeError, OSError):
                pass  # stays "?": the finding stands, the name is what could not be established

    ran_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    # "Nothing we examined ever ran CI" is a statement about this audit's sight, not about
    # the merges. It arrives as a wall of no_ci findings on a run that would otherwise
    # exit 0 -- which is exactly what a dead webhook plus the documented --admin escape
    # hatch looks like (operator decision 2026-11-17: admin-merge during a CI outage so
    # the outage cannot freeze the fix for the outage). Inconclusive, with the reason
    # printed, because the next reader has to be told WHICH doubt this is.
    ci_dead = audit.heads_zero_ci >= ALL_ZERO_MIN and audit.heads_ci_ran == 0
    reasons: list[str] = []
    if audit.api_failures:
        reasons.append("api-failures")
    if ci_dead:
        reasons.append(f"all-{audit.heads_zero_ci}-audited-heads-had-zero-ci-status")
    verdict = ("inconclusive" if reasons
               else "overrides-found" if audit.overrides
               else "no-ci-gaps" if audit.no_ci else "clean")

    def show(kind: str, f: Finding) -> str:
        return (f"  {kind:<11} #{f.number} {f.purpose}: {f.context}={f.state} "
                f"merged by {f.merged_by} at {f.merged_at} head {f.head} — {f.title}")

    if args.json:
        print(json.dumps({
            "ran_at": ran_at, "repo": args.repo, "since": args.since or None,
            "mode": "fixture" if args.fixture_dir else "live",
            "controls": [c.__dict__ for c in controls],
            "prs_audited": audit.prs_audited, "statuses_queried": audit.statuses_queried,
            "api_failures": audit.api_failures, "verdict": verdict,
            "reason": "|".join(reasons) or "none",
            "heads_ci_ran": audit.heads_ci_ran, "heads_zero_ci": audit.heads_zero_ci,
            "overrides": [f.__dict__ for f in audit.overrides],
            "no_ci": [f.__dict__ for f in audit.no_ci],
            "acknowledged": [f.__dict__ for f in audit.acknowledged],
            "clean": audit.clean, "uncontrolled": audit.uncontrolled,
        }, indent=2))
    else:
        for f in audit.overrides:
            print(show("OVERRIDE", f))
        for f in audit.no_ci:
            print(show("no-CI", f))
        for f in audit.acknowledged:
            print(show("ack", f))
        print(f"  ran_at={ran_at} mode={'fixture' if args.fixture_dir else 'live'} "
              f"prs_audited={audit.prs_audited} statuses_queried={audit.statuses_queried} "
              f"api_failures={audit.api_failures} clean={audit.clean} "
              f"uncontrolled={audit.uncontrolled} overrides={len(audit.overrides)} "
              f"no_ci={len(audit.no_ci)} acknowledged={len(audit.acknowledged)} "
              f"heads_ci_ran={audit.heads_ci_ran} heads_zero_ci={audit.heads_zero_ci} "
              f"verdict={verdict} reason={'|'.join(reasons) or 'none'}")

    if audit.api_failures or ci_dead:
        return 2
    if audit.overrides:
        return 1
    # no-CI gaps alone do not fail the run: they say a check was not in a position to
    # block anything, which is a coverage problem to read, not evidence of an override.
    return 0


if __name__ == "__main__":
    sys.exit(main())
