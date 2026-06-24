#!/usr/bin/env bash
# test-tutorial.sh — lint the from-scratch tutorial: completeness + no placeholders +
# every referenced playbook exists + each step says which machine to run on.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$ROOT/docs/runbooks/tutorial"
fail=0
files=(00-overview 01-prerequisites 02-bootstrap-head 03-converge 04-provision-storage \
       05-provision-compute 06-validate 07-lifecycle 08-repair)
for f in "${files[@]}"; do
  p="$T/$f.md"
  if [ -f "$p" ]; then echo "  ok: $f.md exists"; else echo "  FAIL: $f.md missing"; fail=1; continue; fi
  if grep -qiE 'TBD|TODO|FIXME|fill in|placeholder' "$p"; then echo "  FAIL: $f.md has a placeholder"; fail=1; fi
done
# no Redfish anywhere in the tutorial
if grep -rqiE 'redfish' "$T" 2>/dev/null; then echo "  FAIL: tutorial references Redfish"; fail=1; else echo "  ok: no Redfish in tutorial"; fi
# bootstrap doc names the head BMC + a vmedia mechanism
grep -qE '192\.168\.40\.31' "$T/02-bootstrap-head.md" && echo "  ok: head BMC documented" || { echo "  FAIL: head BMC missing"; fail=1; }
grep -qiE 'SMCIPMITool|iKVM' "$T/02-bootstrap-head.md" && echo "  ok: vmedia mechanism documented" || { echo "  FAIL: vmedia mechanism missing"; fail=1; }
# every referenced playbook actually exists
for pb in $(grep -rhoE 'playbooks/[a-z-]+\.yml' "$T" | sort -u); do
  if [ -f "$ROOT/ansible/$pb" ]; then echo "  ok: $pb exists"; else echo "  FAIL: tutorial references missing $pb"; fail=1; fi
done
# machine labels present where it matters
grep -qiE 'workstation' "$T/02-bootstrap-head.md" && echo "  ok: bootstrap labels workstation" || { echo "  FAIL: no workstation label"; fail=1; }
grep -qiE 'node-7' "$T/05-provision-compute.md" && echo "  ok: compute doc covers node-7 revival" || { echo "  FAIL: node-7 revival missing"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
