#!/usr/bin/env bash
# test-chrony-server-selfheal.sh — offline checks that chrony.yml verifies chronyd's
# actual live listening behavior every converge, not just the rendered config's content.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHRONY="$ROOT/ansible/roles/head/tasks/chrony.yml"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }
[ -f "$CHRONY" ] || { echo "FAIL: $CHRONY missing"; exit 1; }

check "still renders the chrony server config template" 'chrony-server\.conf\.j2' "$CHRONY"
check "still enables/starts chronyd" 'name: chronyd' "$CHRONY"

# Live incident, 2026-09-01: chronyd ran from 2026-06-29 to 2026-09-01 never actually
# listening on UDP 123 despite /etc/chrony.conf being correct that whole time -- the
# long-running process just never restarted to pick up a config that (at some earlier
# point) became correct, and Ansible's notify-on-change handler above only fires when
# the template's rendered CONTENT changes, so nothing forced a reconciliation once the
# file stopped drifting. Discovered only because an 8-node srun job failed with "Job
# credential expired" (munge needs synced clocks). See memory
# chronyd-server-silently-broken-since-june.md.
check "checks chronyd's actual live listening state every converge (not just config content)" \
  'ss -uln' "$CHRONY"
check "self-heal check is keyed on the head's own IP:123 actually appearing in the listen table" \
  "\(head_ip \+ '.123'\) not in chrony_listen_check\.stdout" "$CHRONY"
check "self-heals by restarting chronyd (not just notifying a handler that may never fire again) if it is found NOT actually serving NTP" \
  'state: restarted' "$CHRONY"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
