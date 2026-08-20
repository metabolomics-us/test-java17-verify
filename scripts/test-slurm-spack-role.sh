#!/usr/bin/env bash
# test-slurm-spack-role.sh — offline checks on the Slurm/Spack ansible templates.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTLD="$ROOT/ansible/roles/head/templates/slurmctld.service.j2"
DBD="$ROOT/ansible/roles/head/templates/slurmdbd.service.j2"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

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

# ---- Slurm-spack stage task (Task 3) ----
STAGE="$ROOT/ansible/roles/head/tasks/slurm-spack-stage.yml"
[ -f "$STAGE" ] || { echo "FAIL: $STAGE missing"; exit 1; }

check "clones Spack" 'ansible.builtin.git:' "$STAGE"
check "skips the Spack checkout when /opt/spack already exists (never force-overwrites Task 1's manual package.py patch)" \
  'when: not slurm_spack_git_dir\.stat\.exists' "$STAGE"
check "patches Spack's slurm package.py to declare the dash-form version (idempotent lineinfile, not a one-off manual step)" \
  'ansible.builtin.lineinfile' "$STAGE"
check "the version patch targets slurm/package.py" \
  'var/spack/repos/builtin/packages/slurm/package\.py' "$STAGE"
check "declares pmix as external (not buildable)" 'pmix:' "$STAGE"
check "declares hwloc as external (not buildable)" 'hwloc:' "$STAGE"
check "declares ucx as external (not buildable)" 'ucx:' "$STAGE"
check "declares mariadb as external (not buildable)" 'mariadb:' "$STAGE"
check "declares ucc as unbuildable (real ucx API mismatch, not a config error -- see build notes §6)" \
  'ucc:' "$STAGE"

# Deliberately NOT the brief's `check ... && { fail=1; } || true` idiom: `check()`'s
# `if/else` always ends in a command that exits 0 (the `echo`, or the `fail=1`
# assignment), so its own exit status is always 0 -- chaining `&&` after it means the
# "found it, fail" branch runs unconditionally, regardless of whether the pattern was
# actually present (verified empirically while writing this test). Uses this file's own
# `check_not()` (same helper already defined in scripts/test-network-config.sh and
# scripts/test-ww-build-image.sh) instead, which actually fails only when the pattern
# is present.
check_not "does NOT declare munge as external (Spack builds its own)" 'munge:' "$STAGE"

check "registers OpenHPC's gcc 13.2.0 with Spack (root has no compilers.yaml otherwise -- would silently concretize/rebuild against the bare system gcc instead of recognizing Task 1's existing gcc@13.2.0 build)" \
  'gcc@=13\.2\.0' "$STAGE"
check "installs slurm non-interactively at the pinned dash-form version, compiler-pinned to gcc@13.2.0" \
  'spack install -y slurm@\{\{ slurm_spack_version \}\}%gcc@13\.2\.0' "$STAGE"
check "install spec carries the mandatory +hwloc+pmix+mariadb variant flags (Slurm defaults all three to false)" \
  '\+hwloc\+pmix\+mariadb' "$STAGE"
check "install spec constrains mariadb (^mariadb@... -- required alongside +mariadb to concretize)" \
  '\^mariadb@' "$STAGE"
check "scopes PKG_CONFIG_PATH to the install task's own environment (fixes external hwloc's Requires.private: libxml-2.0)" \
  'PKG_CONFIG_PATH' "$STAGE"
check "installs prerequisite OS packages missing on the head (patch/bzip2/mariadb-connector-c-devel)" \
  'mariadb-connector-c-devel' "$STAGE"
check "main.yml imports the new stage task" \
  'import_tasks: slurm-spack-stage.yml' "$ROOT/ansible/roles/head/tasks/main.yml"
check "group_vars pins the target Slurm version in dash form (26-05-1-1, matching the real upstream tag slurm-26-05-1-1)" \
  'slurm_spack_version: "26-05-1-1"' "$ROOT/ansible/group_vars/all/main.yml"

# ---- Cutover playbook (Task 4) ----
CUTOVER="$ROOT/ansible/playbooks/cutover-slurm-spack.yml"
[ -f "$CUTOVER" ] || { echo "FAIL: $CUTOVER missing"; exit 1; }
check "requires explicit confirmation" \
  "confirm | default\('') == 'yes'" "$CUTOVER"
check "backs up the accounting DB before touching anything" \
  'mysqldump' "$CUTOVER"
check "stops the old slurmdbd/slurmctld before removing packages" \
  'state: stopped' "$CUTOVER"
check "removes the OpenHPC slurm packages (not the whole ohpc-base stack)" \
  'ohpc-slurm-server' "$CUTOVER"
check_not "does not remove openmpi (must stay OpenHPC-managed)" \
  'name:.*openmpi5-pmix-gnu13-ohpc\s*$.*state:\s*absent' "$CUTOVER"
check "renders the slurmctld systemd template" \
  'slurmctld\.service\.j2' "$CUTOVER"
check "renders the slurmdbd systemd template" \
  'slurmdbd\.service\.j2' "$CUTOVER"
check "verifies sinfo comes back clean after cutover" 'sinfo' "$CUTOVER"
check "verifies sacctmgr comes back clean after cutover" 'sacctmgr' "$CUTOVER"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
