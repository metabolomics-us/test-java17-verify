#!/usr/bin/env bash
# test-spack-rebuild-slurm.sh — offline checks on spack-rebuild-slurm.sh.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/spack-rebuild-slurm.sh"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT missing"; exit 1; }
[ -x "$SCRIPT" ] || { echo "FAIL: $SCRIPT not executable"; fail=1; }
check "takes the target version as its one required argument" \
  'VERSION="\$\{1:?' "$SCRIPT"
check "updates the group_vars pin" 'slurm_spack_version' "$SCRIPT"
check "stages the new build via the normal head converge" \
  'site\.yml --tags head' "$SCRIPT"
check "runs the gated cutover playbook with explicit confirm" \
  'cutover-slurm-spack\.yml -e confirm=yes' "$SCRIPT"
check "rebuilds the compute image" 'site\.yml --tags image' "$SCRIPT"
check "rolls the compute nodes" 'rolling-reboot-compute\.sh' "$SCRIPT"
check "pauses for confirmation before the destructive cutover step" \
  'read -r -p' "$SCRIPT"
check "documents Spack's dash-separated version form, not the dotted release name" \
  '26-[0-9]+-[0-9]+-[0-9]+' "$SCRIPT"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
