#!/usr/bin/env bash
# test-rolling-reboot-compute.sh — offline checks on rolling-reboot-compute.sh.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/rolling-reboot-compute.sh"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT missing"; exit 1; }
[ -x "$SCRIPT" ] || { echo "FAIL: $SCRIPT not executable"; fail=1; }
check "defaults to the standard 8-node compute list" \
  'NODES="\$\{NODES:-1 3 4 5 6 7 8 9\}"' "$SCRIPT"
check "reboots via systemctl over ssh, one node at a time" \
  'ssh .* "\$node" .*systemctl reboot' "$SCRIPT"
check "waits for the node to leave idle before declaring it down" \
  'while.*idle' "$SCRIPT"
check "waits for the node to return to idle with a bounded timeout" \
  'WAIT_UP' "$SCRIPT"
check "reports a node that never came back rather than hanging forever" \
  'did NOT return to idle' "$SCRIPT"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
