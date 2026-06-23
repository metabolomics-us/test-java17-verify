#!/usr/bin/env bash
# test-warewulf-image-role.sh — offline checks on the warewulf_image role.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
M="$ROOT/ansible/roles/warewulf_image/tasks/main.yml"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }
[ -f "$M" ] || { echo "FAIL: $M missing"; exit 1; }
check "calls ww-build-image.sh"          'ww-build-image\.sh'             "$M"
check "passes HEAD_IP from head_ip"      'HEAD_IP:.*head_ip'              "$M"
check "passes DNS from cluster_dns"      'DNS:.*cluster_dns'              "$M"
check "tagged image"                     'image'                         "$M"
( cd "$ROOT/ansible" && ansible-playbook site.yml --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: full site.yml syntax-check" || { echo "  FAIL: site.yml syntax-check"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
