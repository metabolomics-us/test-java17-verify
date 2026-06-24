#!/usr/bin/env bash
# test-health-classify.sh — unit tests for the remediation classifier.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
C="$ROOT/scripts/health-classify.py"
fail=0
expect(){ # state reason reachable expected
  got="$(printf '%s\t%s\t%s\n' "$1" "$2" "$3" | python3 "$C" --classify)"
  if [ "$got" = "$4" ]; then echo "  ok: ($1,$2,$3)->$4"; else echo "  FAIL: ($1,$2,$3) got '$got' want '$4'"; fail=1; fi; }

expect "down*"   ""                 "yes" "restart"   # not responding but reachable -> restart slurmd
expect "idle*"   ""                 "yes" "restart"
expect "drained" "reboot"           "yes" "resume"    # transient reason -> resume
expect "drain"   "health-check"     "yes" "resume"
expect "drained" "Low RealMemory"   "yes" "report"    # hardware/data keyword -> report
expect "drained" "beegfs unmounted" "yes" "report"
expect "down"    "node down"        "no"  "report"    # unreachable -> never auto-fix
expect "idle"    ""                 "yes" "ok"        # healthy idle -> ok (NOT report; report = needs attention -> fails health-check)
expect "idle"    "none"             "yes" "ok"        # sinfo %E can render "none"
expect "allocated" ""               "yes" "ok"        # running jobs -> healthy
expect "mixed"   ""                 "yes" "ok"
expect "completing" ""              "yes" "ok"
expect "maint"   "scheduled"        "yes" "report"    # not a healthy state -> escalate (unknown/non-healthy)
expect "down"    ""                 "yes" "report"    # down + no reason + reachable -> NEVER auto-resume (C1)
expect "down"    "reboot"           "yes" "report"    # down + transient-sounding reason still escalates
expect "drain"   "operator note"    "yes" "resume"    # drain + unknown non-danger reason -> conservative resume (pins policy)
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
