#!/usr/bin/env bash
# test-bootstrap.sh — offline (DRY_RUN + bash -n) checks for the Phase-0 scripts.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }

for s in bootstrap/install-head.sh bootstrap/handoff.sh; do
  bash -n "$ROOT/$s" && echo "  ok: $s parses" || { echo "  FAIL: $s syntax"; fail=1; }
done

I="$ROOT/bootstrap/install-head.sh"
out="$(IPMI_USER=testuser IPMI_PASSWORD=testpass ISO=/tmp/rocky.iso DRY_RUN=1 bash "$I" 2>&1)" || true
echo "$out" | grep -qE 'ipmitool -I lanplus -H 192\.168\.40\.31' && echo "  ok: drives head BMC over IPMI lanplus" || { echo "  FAIL: no IPMI to 40.31"; fail=1; }
echo "$out" | grep -qiE 'redfish' && { echo "  FAIL: must not reference Redfish"; fail=1; } || echo "  ok: no Redfish reference"
echo "$out" | grep -qiE 'SMCIPMITool|iKVM|virtual media' && echo "  ok: documents vmedia mechanism" || { echo "  FAIL: no vmedia mechanism"; fail=1; }
echo "$out" | grep -qE 'chassis (power|bootdev)' && echo "  ok: power/bootdev control" || { echo "  FAIL: no power/bootdev"; fail=1; }

H="$ROOT/bootstrap/handoff.sh"
check "handoff clones to /root/cluster" '/root/cluster'                 "$H"
check "handoff installs ansible-core"   'ansible-core'                  "$H"
check "handoff installs collections"    'ansible-galaxy .*requirements\.yml' "$H"

P="$ROOT/ansible/playbooks/bootstrap-head.yml"
( cd "$ROOT/ansible" && ansible-playbook playbooks/bootstrap-head.yml --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: bootstrap-head.yml syntax" || { echo "  FAIL: bootstrap-head.yml syntax"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
