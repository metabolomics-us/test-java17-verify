#!/usr/bin/env python3
"""health-classify.py — decide the safe remediation for a Slurm node state.

--classify mode: read TAB-separated `state<TAB>reason<TAB>reachable(yes/no)` lines
on stdin, print one action per line: resume | restart | report.

Rules (only safe, reversible actions are auto-applied by health-check.yml):
  - unreachable            -> report   (likely hardware/PXE; never auto-touch)
  - state ends with '*'    -> restart  (slurmd not responding but host reachable)
  - drain/drained + transient reason -> resume
  - drain/drained + danger keyword   -> report
  - anything else (incl. healthy)    -> report (no-op for health-check)
"""
import sys

TRANSIENT = {"", "reboot", "health-check", "scratch-fix",
             "node unexpectedly rebooted", "reboot timed out"}
DANGER = ("mem", "ecc", "disk", "hardware", "beegfs", "data",
          "temperature", "fault", "nvme", "raid")


def classify(state, reason, reachable):
    state = state.strip().lower()
    reason = reason.strip()
    if reachable.strip().lower() not in ("yes", "true", "1"):
        return "report"
    if state.endswith("*"):
        return "restart"
    base = state.rstrip("*")
    if base in ("drain", "drained", "down"):
        rl = reason.lower()
        # `down` is NEVER auto-resumed: a crashed/OOM/panicked node is often marked
        # down with no reason before slurmctld attaches one — always escalate to report.
        if base != "down" and rl in TRANSIENT:
            return "resume"
        if any(k in rl for k in DANGER):
            return "report"
        # drain/drained with an unknown, non-danger reason: operator-drained, safe to
        # resume once cleared. `down` (no danger keyword) still escalates to report.
        return "resume" if base != "down" else "report"
    return "report"


def main():
    if "--classify" not in sys.argv:
        print("usage: health-classify.py --classify  (reads state<TAB>reason<TAB>reachable)", file=sys.stderr)
        return 2
    for line in sys.stdin:
        if not line.strip():
            continue
        parts = line.rstrip("\n").split("\t")
        state = parts[0] if len(parts) > 0 else ""
        reason = parts[1] if len(parts) > 1 else ""
        reachable = parts[2] if len(parts) > 2 else "yes"
        print(classify(state, reason, reachable))
    return 0


if __name__ == "__main__":
    sys.exit(main())
