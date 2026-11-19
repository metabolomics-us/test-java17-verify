#!/usr/bin/env python3
"""Is the scheduled gate-override audit fresh enough to believe?

A scheduler cannot report its own absence. A cron that stopped firing emits nothing, and
nothing is byte-identical to "clean" -- which is why #277 carries a `Last run:` line and
why this module turns the age of that line into an exit code. Reading the tracker by eye
is how three overrides sat unexamined for weeks; a check that reddens is how the next one
gets noticed by somebody other than the person who has to be told.

**NOT WIRED INTO `gates` YET, ON PURPOSE.** #279 still decides *where the timestamp
comes from*: (a) a heartbeat file the cron commits to main, or (b) reading issue #277 over
the API, which needs a token in every PR pipeline on a private repo (measured: anonymous
GET of the tracker is a 404, and no `pull_request`-triggered workflow in this repo has ever
consumed a secret). Those two options differ in privilege, not in arithmetic, so the
**caller** supplies the timestamp and this module decides only whether it is fresh. The
wiring PR afterwards is one line in `ops/ci/woodpecker-gates.sh`, and it must not land
before the cron does -- a freshness check that runs before anything is refreshing the
timestamp goes red on every PR, which is correct behaviour with the wrong sequencing.

Fail-closed rules, all of them tested in `scripts/test-audit-staleness.sh`:

* no timestamp, empty timestamp, unreadable file, malformed heartbeat -> **not fresh**,
  naming the input that could not be read. "I could not tell" is never a pass.
* a timestamp with no UTC offset -> refused. The same string is a different instant in
  every reviewer's timezone, and a heartbeat read 12 hours wrong can mask a 45 day gap.
* `now` earlier than `last_run` -> refused, reported as clock skew. A negative age is not
  evidence of freshness; it is evidence of a broken clock on whatever produced it.
* age **strictly greater** than grace -> stale. Exactly at grace passes, because a
  boundary nobody wrote down turns into two implementations in two reviewers' heads.

Exit 0 fresh, 1 not fresh (including every unreadable input), 2 usage error.
"""

from __future__ import annotations

import argparse
import json
import sys
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta, timezone

REMEDY = ("run `python3 ops/ci/gate-override-audit-notify.py --since auto` by hand, then "
          "find out why the schedule did not")

# 45 days for a `@daily` schedule. A month of nobody noticing is already too long, and
# the number is a policy knob passed on the command line, not a constant buried in a
# comparison. It is a ceiling on tolerated silence, not an estimate of run interval.
DEFAULT_GRACE_DAYS = 45


@dataclass
class Verdict:
    ok: bool
    reason: str
    age_seconds: float | None = None
    grace_days: int = DEFAULT_GRACE_DAYS
    last_run: str | None = None
    # Where the timestamp came from. A reader who is told "unparseable" has to open
    # something, and a reason that does not name the file makes them hunt for it --
    # which is exactly the kind of dead end this module exists to remove.
    source: str | None = None

    @property
    def age_text(self) -> str:
        return format_age(self.age_seconds) if self.age_seconds is not None else "unknown"


def format_age(seconds: float) -> str:
    days, rem = divmod(int(seconds), 86400)
    return f"{days}d{rem // 3600}h"


def parse_instant(value: str, field: str) -> datetime:
    """Parse an ISO-8601 instant that must declare its offset.

    Raises ValueError with a reason token in it, so the caller's report says which rule
    fired rather than leaving a reader to guess what `fromisoformat` disliked.
    """
    text = value.strip()
    if not text:
        raise ValueError(f"no-last-run-recorded: {field} is empty")
    candidate = text[:-1] + "+00:00" if text.endswith(("Z", "z")) else text
    try:
        stamp = datetime.fromisoformat(candidate)
    except ValueError as e:
        raise ValueError(f"unparseable-{field}: {text!r} ({e})") from e
    if stamp.tzinfo is None:
        raise ValueError(f"{field}-lacks-timezone-offset: {text!r} is a different instant "
                         "in every timezone; refuse rather than assume UTC")
    return stamp.astimezone(timezone.utc)


def read_heartbeat(path: str) -> str:
    """Pull a timestamp out of a heartbeat file: bare ISO, or JSON with `ran_at`.

    Both shapes are accepted because option (a) in #279 has not settled which one the cron
    writes, and the reader should not have to be changed twice. Anything the reader cannot
    interpret is reported against the file named, never as "fresh".
    """
    try:
        raw = open(path, encoding="utf-8").read()
    except OSError as e:
        raise ValueError(f"unreadable-heartbeat-file: {path} ({e.strerror or e})") from e
    text = raw.strip()
    if not text:
        raise ValueError(f"no-last-run-recorded: {path} is empty")
    if text.startswith("{"):
        try:
            doc = json.loads(text)
        except json.JSONDecodeError as e:
            raise ValueError(f"malformed-heartbeat-file: {path} ({e.msg})") from e
        stamp = doc.get("ran_at") if isinstance(doc, dict) else None
        if not stamp:
            raise ValueError(f"heartbeat-file-missing-ran_at: {path} has no `ran_at`")
        return str(stamp)
    return text


def judge(last_run: str | None, now: datetime, grace_days: int) -> Verdict:
    """The whole decision, as a function of injected inputs so no test needs a clock."""
    grace_seconds = grace_days * 86400
    if not last_run or not last_run.strip():
        return Verdict(False, "no-last-run-recorded: nothing to judge the schedule against")
    try:
        stamp = parse_instant(last_run, "last-run")
    except ValueError as e:
        return Verdict(False, str(e))
    age = (now - stamp).total_seconds()
    if age < 0:
        return Verdict(False,
                       f"clock-skew: now ({now.isoformat()}) precedes last run "
                       f"({stamp.isoformat()}) by {format_age(-age)}; a negative age is a "
                       "broken clock, not freshness",
                       age, grace_days, stamp.isoformat())
    if age > grace_seconds:
        return Verdict(False,
                       f"stale: last run was {format_age(age)} ago, grace is "
                       f"{grace_days}d", age, grace_days, stamp.isoformat())
    return Verdict(True, f"fresh: last run {format_age(age)} ago, grace {grace_days}d",
                   age, grace_days, stamp.isoformat())


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description=__doc__.splitlines()[0] + " -- NOT WIRED INTO gates yet; the caller "
        "supplies the timestamp (see #279 for the source decision).",
        epilog="Exit 0 fresh, 1 not fresh (including unreadable input), 2 usage error.")
    src = ap.add_mutually_exclusive_group()
    src.add_argument("--last-run-iso", help="timestamp of the last successful audit run")
    src.add_argument("--last-run-file", help="file holding that timestamp (bare ISO, or "
                                             "JSON with a `ran_at` key)")
    ap.add_argument("--now", default=None,
                    help="override 'now' (injectable so tests are deterministic)")
    ap.add_argument("--grace-days", type=int, default=DEFAULT_GRACE_DAYS,
                    help=f"tolerated silence (default {DEFAULT_GRACE_DAYS}d for @daily)")
    ap.add_argument("--json", action="store_true", help="machine-readable verdict")
    args = ap.parse_args(argv)

    try:
        if args.now is not None:
            now = parse_instant(args.now, "now")
        else:
            now = datetime.now(timezone.utc)
    except ValueError as e:
        # A bad --now is a caller mistake, not a stale audit: say so and stop, rather
        # than judging against a time we do not believe.
        print(f"usage error: {e}", file=sys.stderr)
        return 2

    source = args.last_run_file or ("--last-run-iso" if args.last_run_iso else "none")
    try:
        last_run = read_heartbeat(args.last_run_file) if args.last_run_file else args.last_run_iso
    except ValueError as e:
        return report(Verdict(False, str(e), None, args.grace_days, None, source), args.json)

    verdict = judge(last_run, now, args.grace_days)
    verdict.source = source
    return report(verdict, args.json)


def report(v: Verdict, as_json: bool) -> int:
    if as_json:
        json.dump(asdict(v), sys.stdout, indent=2, sort_keys=True)
        print()
    else:
        print(f"  {v.reason} (age={v.age_text}, grace={v.grace_days}d, "
              f"last_run={v.last_run or 'none'}, source={v.source or 'none'})")
    if not v.ok:
        # The reader of a red check wants the next command, not a philosophy.
        print(f"  not fresh -> {REMEDY}", file=sys.stderr)
    return 0 if v.ok else 1


if __name__ == "__main__":
    sys.exit(main())
