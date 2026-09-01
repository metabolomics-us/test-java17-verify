#!/usr/bin/env bash
#
# test-head-modules-precedence.sh — locks the fix for CVMFS shadowing the local
# Slurm module. No local `slurm` modulefile existed, so `module load slurm`
# resolved only from CVMFS's spack tree (slurm/26-05-1-1), which then talks the
# wrong wire protocol to this cluster's local 25.11.4 slurmctld ("Insane message
# length" errors). Fix: (1) local `slurm` modulefile so it's resolvable at all,
# (2) zz-cvmfs-modules.sh appends instead of prepends CVMFS's MODULEPATH, so
# Lmod's "Find First Rule" picks the local module over CVMFS's on a name clash,
# (3) a profile.d autoload script (hive-style) that loads it for non-root logins.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CVMFS="$ROOT/ansible/roles/head/tasks/cvmfs.yml"
SLURM="$ROOT/ansible/roles/head/tasks/slurm.yml"

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

check "cvmfs.yml appends to MODULEPATH (local modules win on a name clash)" \
  'MODULEPATH=\$\{MODULEPATH:\+\$MODULEPATH:\}/cvmfs/hpc\.ucdavis\.edu' "$CVMFS"
check_not "cvmfs.yml no longer prepends CVMFS ahead of the existing MODULEPATH" \
  'MODULEPATH=/cvmfs/hpc\.ucdavis\.edu.*\$\{MODULEPATH:\+:\$MODULEPATH\}' "$CVMFS"

check "slurm.yml writes a local slurm modulefile" \
  '/opt/ohpc/pub/modulefiles/slurm/25\.11\.4' "$SLURM"
check "slurm.yml pins the local slurm module as default via .version" \
  '/opt/ohpc/pub/modulefiles/slurm/\.version' "$SLURM"
check "local slurm modulefile documents why it exists (no PATH changes needed)" \
  'already.*PATH|no PATH changes' "$SLURM"

check "slurm.yml writes a modules autoload profile.d script" \
  '/etc/profile\.d/zzz-hpc-modules-autoload\.sh' "$SLURM"
check "autoload script sorts after zz-cvmfs-modules.sh (zzz > zz-)" \
  'zzz-hpc-modules-autoload' "$SLURM"
check "autoload script loads slurm" 'module load slurm' "$SLURM"
check "autoload script loads gnu13 + openmpi5" 'module load gnu13' "$SLURM"
check "autoload script is a no-op inside Slurm job steps" 'SLURM_NODELIST' "$SLURM"
check "autoload script skips root" 'id -u.*-ne 0|EUID' "$SLURM"
check "autoload script only runs for interactive shells (not every scripted/Ansible SSH command)" \
  'case \$- in' "$SLURM"
check "interactive guard checks for the 'i' shell option" '\*i\*\)' "$SLURM"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
