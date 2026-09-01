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
# Restores PR #115's Spack-slurmd prefix lookup (reverted by PR #121), now disambiguated
# by target=slurm_spack_compute_target: once PR #122/#123 added a second, separately
# targeted Spack build alongside the head-native one, an unconstrained
# 'spack location -i slurm@version' would match both and error out ("matches multiple
# packages") instead of resolving to the compute-specific build this image actually
# needs to copy in.
# Live run 2026-09-01: target= alone stopped being unique once PR #126's +cgroup fix
# left a SECOND compute-targeted spec installed alongside the original cgroup-less one
# (same version, same target, different variant) -- `spack location -i` errored with
# "matches multiple packages". +cgroup added to disambiguate down to the real one.
check "locates the compute-targeted Spack Slurm prefix (not the head-native build, and not a superseded pre-+cgroup compute build)" \
  'spack location -i slurm@\{\{ slurm_spack_version \}\} target=\{\{ slurm_spack_compute_target \}\} \+cgroup' "$M"
check "passes the resolved prefix to ww-build-image.sh as SLURM_SPACK_PREFIX"      'SLURM_SPACK_PREFIX:.*image_slurm_spack_prefix' "$M"
( cd "$ROOT/ansible" && ansible-playbook site.yml --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: full site.yml syntax-check" || { echo "  FAIL: site.yml syntax-check"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
