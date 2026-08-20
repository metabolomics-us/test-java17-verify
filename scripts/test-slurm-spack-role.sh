#!/usr/bin/env bash
# test-slurm-spack-role.sh — offline checks on the Slurm/Spack ansible templates.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTLD="$ROOT/ansible/roles/head/templates/slurmctld.service.j2"
DBD="$ROOT/ansible/roles/head/templates/slurmdbd.service.j2"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

[ -f "$CTLD" ] || { echo "FAIL: $CTLD missing"; exit 1; }
[ -f "$DBD" ]  || { echo "FAIL: $DBD missing"; exit 1; }

check "slurmctld unit ExecStart uses the Spack prefix variable" \
  'ExecStart=\{\{ slurm_spack_prefix \}\}/sbin/slurmctld' "$CTLD"
check "slurmctld unit is Type=notify (matches upstream)" '^Type=notify' "$CTLD"
check "slurmdbd unit ExecStart uses the Spack prefix variable" \
  'ExecStart=\{\{ slurm_spack_prefix \}\}/sbin/slurmdbd' "$DBD"
# NOTE: upstream etc/slurmdbd.service.in (Slurm 26.05.1, verbatim per
# docs/runbooks/slurm-spack-build-notes.md) uses Type=simple, not
# Type=notify -- unlike slurmctld.service.in. This check preserves that
# upstream-verbatim fact rather than the brief's original (pre-Task-1)
# guess that both units were Type=notify.
check "slurmdbd unit is Type=simple (matches upstream)" '^Type=simple' "$DBD"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
