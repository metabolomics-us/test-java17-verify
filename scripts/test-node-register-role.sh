#!/usr/bin/env bash
# test-node-register-role.sh — offline checks on the node_register role.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
M="$ROOT/ansible/roles/node_register/tasks/main.yml"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }
[ -f "$M" ] || { echo "FAIL: $M missing"; exit 1; }
check "calls ww-register-nodes.sh"      'ww-register-nodes\.sh'            "$M"
check "passes GATEWAY from cluster_gateway" 'GATEWAY:.*cluster_gateway'    "$M"
check "asserts macs.csv exists"         'inventory/macs\.csv'             "$M"
check "tagged register"                 'register'                        "$M"
check "passes IMAGE from warewulf_image_name" 'IMAGE:.*warewulf_image_name' "$M"
( cd "$ROOT/ansible" && ansible-playbook site.yml --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: site.yml syntax-check" || { echo "  FAIL: site.yml syntax-check"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
