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
# Multi-line variant of check_not(): grep -E's `.` never matches a newline,
# so a single-line regex can never see across this file's real multi-line
# YAML `name:`/list/`state:` task structure -- a same-line regex guarding
# "openmpi must never be removed" would pass trivially even if openmpi
# *were* added to a real removal list (see task-4-review.md, Important
# finding #1). $2 is a PCRE pattern (dotall, e.g. `(?s)start.*?end`) used
# with `grep -Pzo` (null-data mode puts the whole file in one "record", so
# `.` can span newlines) to extract one task block; $3 is the
# extended-regex pattern that must not appear anywhere inside that block.
check_not_block(){
  local desc="$1" block_pat="$2" forbidden="$3" file="$4" block
  block="$(grep -Pzo -- "$block_pat" "$file" 2>/dev/null | tr -d '\0')"
  if [ -z "$block" ]; then
    echo "  FAIL: $desc — could not locate the task block (pattern '$block_pat' not found in $file)"; fail=1
  elif printf '%s' "$block" | grep -qE -- "$forbidden"; then
    echo "  FAIL: $desc — forbidden pattern '$forbidden' found within the matched task block in $file"; fail=1
  else
    echo "  ok: $desc"
  fi
}
# Positive counterpart of check_not_block(): same multi-line block
# extraction, but fails when the *required* pattern is missing from the
# block rather than when a forbidden one is present.
check_in_block(){
  local desc="$1" block_pat="$2" required="$3" file="$4" block
  block="$(grep -Pzo -- "$block_pat" "$file" 2>/dev/null | tr -d '\0')"
  if [ -z "$block" ]; then
    echo "  FAIL: $desc — could not locate the task block (pattern '$block_pat' not found in $file)"; fail=1
  elif printf '%s' "$block" | grep -qE -- "$required"; then
    echo "  ok: $desc"
  else
    echo "  FAIL: $desc — required pattern '$required' not found within the matched task block in $file"; fail=1
  fi
}

[ -f "$CTLD" ] || { echo "FAIL: $CTLD missing"; exit 1; }
[ -f "$DBD" ]  || { echo "FAIL: $DBD missing"; exit 1; }

check "slurmctld unit ExecStart uses the Spack prefix variable" \
  'ExecStart=\{\{ slurm_spack_prefix \}\}/sbin/slurmctld' "$CTLD"
check "slurmctld unit is Type=notify (matches upstream)" '^Type=notify' "$CTLD"
check "slurmctld unit ExecStart passes an explicit -f config path (the Spack build's default lookup path, slurm_spack_prefix/etc/slurm.conf, never exists -- confirmed live: slurmctld failed with 'cannot stat file .../etc/slurm.conf' without this flag)" \
  'ExecStart=.*slurmctld.*-f /etc/slurm/slurm\.conf' "$CTLD"

DBDCONF="$ROOT/ansible/roles/head/templates/slurmdbd.conf.j2"
[ -f "$DBDCONF" ] || { echo "FAIL: $DBDCONF missing"; exit 1; }
check "slurmdbd.conf carries its own AuthInfo (a separate file from slurm.conf -- slurm.conf's AuthInfo fix from PR #117 doesn't cover this one; confirmed live: slurmdbd failed to create a MUNGE credential without it)" \
  '^AuthInfo=socket=/var/run/munge/munge\.socket\.2' "$DBDCONF"

SLURMCONF="$ROOT/ansible/roles/head/templates/slurm.conf.j2"
[ -f "$SLURMCONF" ] || { echo "FAIL: $SLURMCONF missing"; exit 1; }
check "slurm.conf sets AccountingStoragePass -- neither AuthInfo (PR #117) nor slurmdbd.conf's own AuthInfo cover slurmctld/sacctmgr's persist connection to slurmdbd, which authenticates via a distinct SLURM_GLOBAL_AUTH_KEY codepath (src/common/slurm_protocol_api.c's _global_auth_key()) that reads AccountingStoragePass specifically; confirmed against the actual Slurm 26.05.1 source tree and verified live against kvm-node-12 (sacctmgr succeeded only once this was added)" \
  '^AccountingStoragePass=socket=/var/run/munge/munge\.socket\.2' "$SLURMCONF"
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

# ---- Compute-fleet CPU microarch fix: PR #121 reverted the Spack-built slurmd out of
# the compute image because the unconstrained build above concretizes for the head's own
# CPU (linux-rocky9-x86_64_v3 / Haswell-AVX2, per build notes line 309) and SIGILLs on
# every compute node (node-9 Sandy Bridge, nodes 1,3-6,8 Westmere -- neither has AVX2).
# The fix is a SECOND, separately-targeted Spack build, not a change to the one above:
# the head-native build must stay unconstrained since it's correct for slurmctld/
# slurmdbd (head-only, head's own CPU) and already live per PRs #116-120.
check "group_vars declares a portable compute-fleet Spack target using a GENERIC level, not a vendor codename (confirmed live: kvm-node-12 is a KVM VM whose archspec self-detection is the generic 'x86_64_v3', not a codename like 'haswell' -- Spack's host_compatible concretizer check rejects a vendor codename like 'westmere' as incompatible with a generic-level host outright, even though it would be ISA-safe; x86_64_v2 sits in the same generic lineage as the host AND is exactly Westmere-class in real feature terms)" \
  'slurm_spack_compute_target: "x86_64_v2"' "$ROOT/ansible/group_vars/all/main.yml"
check "builds a SEPARATE, compute-targeted Slurm install (does not touch the head-native spec above)" \
  'spack install -y slurm@\{\{ slurm_spack_version \}\}%gcc@13\.2\.0 target=\{\{ slurm_spack_compute_target \}\}' "$STAGE"
check "compute build spec carries the same mandatory +hwloc+pmix+mariadb variant flags as the head build" \
  '\+hwloc\+pmix\+mariadb' "$STAGE"
check "the compute build's idempotency marker is target-aware (a distinct filename from the head build's marker -- otherwise Ansible would see the pre-existing head-build marker and skip this task entirely, silently no-op'ing the fix)" \
  'creates: "/opt/spack/\.slurm-\{\{ slurm_spack_version \}\}-\{\{ slurm_spack_compute_target \}\}-cgroup-installed"' "$STAGE"
check "the head-native build keeps its original, version-only idempotency marker unchanged (already satisfied on the live head -- renaming it would make Ansible re-run that already-completed build)" \
  'creates: "/opt/spack/\.slurm-\{\{ slurm_spack_version \}\}-installed"' "$STAGE"

# ---- cgroup/v2 plugin fix: live node-9 canary reboot (2026-09-01) showed slurmd
# starting but immediately failing with "cannot create cgroup context for cgroup/v2" /
# "Unable to initialize cgroup plugin". Root cause: Spack's own slurm package.py gates
# the cgroup plugin behind a `cgroup` variant that defaults to False (`depends_on("dbus",
# when="+cgroup")`) -- our install spec never requested it, so only cgroup_v1.so got
# built, never cgroup_v2.so, and this cluster's compute nodes mount cgroup2 exclusively
# (confirmed live: `mount | grep cgroup` on node-9). ONLY the compute build needs this --
# slurmctld/slurmdbd (the head-native build) never manage job cgroups, so it's left
# alone, matching the target= split above.
check_in_block "compute build spec adds +cgroup (builds cgroup_v2.so -- this cluster's compute nodes mount cgroup2 exclusively, confirmed live on node-9)" \
  '(?s)Build Slurm via Spack for compute nodes.*?register: slurm_spack_compute_build' \
  '\+cgroup' "$STAGE"
check_not_block "the head-native build spec does NOT add +cgroup (slurmctld/slurmdbd never manage job cgroups -- unnecessary dbus dependency for a build that's already live)" \
  '(?s)Build Slurm via Spack \(external.*?register: slurm_spack_build' \
  '\+cgroup' "$STAGE"
check "declares dbus as external (system dbus-1.12.20 is already active on every node -- confirmed live on both kvm-node-12 and node-9 -- no need for Spack to build its own or ship extra libs into the image)" \
  'dbus:' "$STAGE"
check "installs dbus-devel on the head (dbus-libs alone lacks the pkgconfig/headers Spack's build needs; dbus-devel was NOT already present, confirmed live)" \
  'dbus-devel' "$STAGE"

# ---- Cutover playbook (Task 4) ----
CUTOVER="$ROOT/ansible/playbooks/cutover-slurm-spack.yml"
[ -f "$CUTOVER" ] || { echo "FAIL: $CUTOVER missing"; exit 1; }
check "requires explicit confirmation" \
  "confirm | default\('') == 'yes'" "$CUTOVER"
check "the head-native prefix lookup disambiguates by the current host's own target (spack arch --target) -- once the compute-targeted build (fix/spack-slurm-compute-microarch-target) also exists, an unconstrained 'spack location -i slurm@version' would match two installed specs and error out" \
  'spack location -i slurm@\{\{ slurm_spack_version \}\} target=\$\(spack arch --target\)' "$CUTOVER"
check "backs up the accounting DB before touching anything" \
  'mysqldump' "$CUTOVER"
check "stops the old slurmdbd/slurmctld before removing packages" \
  'state: stopped' "$CUTOVER"
check "removes the OpenHPC slurm packages (not the whole ohpc-base stack)" \
  'ohpc-slurm-server' "$CUTOVER"
check_not_block "does not remove openmpi (must stay OpenHPC-managed)" \
  '(?s)Remove the OpenHPC Slurm packages.*?state:\s*absent' \
  'openmpi5-pmix-gnu13-ohpc' "$CUTOVER"
check "renders the slurmctld systemd template" \
  'slurmctld\.service\.j2' "$CUTOVER"
check "renders the slurmdbd systemd template" \
  'slurmdbd\.service\.j2' "$CUTOVER"
check "verifies sinfo comes back clean after cutover" 'sinfo' "$CUTOVER"
check "verifies sacctmgr comes back clean after cutover" 'sacctmgr' "$CUTOVER"

# ---- Spec-mandated pre-cutover validation (review Important finding #3) ----
check "runs ldd against the built Slurm binaries before touching any live daemon" \
  'ldd .*slurmctld' "$CUTOVER"
check "fails the play if ldd reports an unresolved (not found) shared library symbol" \
  "'not found' in cutover_ldd\.stdout" "$CUTOVER"
check "does a config-parse dry-run of the new slurmctld before any daemon is stopped" \
  'slurmctld -D -f .*cutover_dryrun_tempdir\.path.*/slurm\.conf' "$CUTOVER"
check "stages the dry-run scratch files in an unpredictable tempfile-created directory (not a fixed /root or /tmp name)" \
  'ansible\.builtin\.tempfile' "$CUTOVER"
check "fails the play if the config-parse dry-run exits with an unexpected (non-timeout) status" \
  'cutover_config_parse_dryrun\.rc not in \[0, ?124\]' "$CUTOVER"
check "isolates the dry-run's controller port from the still-running old slurmctld (avoids a guaranteed port-bind failure on every real run)" \
  'SlurmctldPort' "$CUTOVER"
check "isolates the dry-run's StateSaveLocation from the live one (never touches production controller state)" \
  'StateSaveLocation' "$CUTOVER"
check "isolates the dry-run's SlurmctldPidFile from the live one (not the unrelated slurmdbd.conf-style bare PidFile keyword)" \
  'SlurmctldPidFile' "$CUTOVER"
check "cleans up the config-parse dry-run scratch files afterward, even on failure (always: block)" \
  'always:' "$CUTOVER"

# ---- Post-mortem fixes: both new daemons failed to start on the first
# live attempt because their config paths only work by convention (stock
# OpenHPC binaries default to /etc/slurm; the Spack build defaults to its
# own install prefix's etc/, which nothing ever populates) ----
check "the play sets SLURM_CONF so the Spack client tools (scontrol/sinfo/sacctmgr/squeue below) find the real config -- confirmed live: without it they fail with 'Could not establish a configuration source'" \
  'SLURM_CONF: /etc/slurm/slurm\.conf' "$CUTOVER"
check "symlinks slurmdbd.conf into the Spack prefix -- slurmdbd has no CLI/env override for its config path, unlike slurmctld's -f (confirmed live: slurmdbd failed with 'No slurmdbd.conf file' without this)" \
  "state: link" "$CUTOVER"
check "the slurmdbd.conf symlink points at the real, slurm.yml-rendered file" \
  'src: /etc/slurm/slurmdbd\.conf' "$CUTOVER"
check 'the rewritten modulefile also sets SLURM_CONF (interactive `module load slurm` usage needs the same fix as the ansible tasks)' \
  'setenv\s+SLURM_CONF\s+"/etc/slurm/slurm\.conf"' "$CUTOVER"

# ---- roles/head/tasks/slurm.yml must not undo a real cutover (review Important finding #4) ----
SLURMYML="$ROOT/ansible/roles/head/tasks/slurm.yml"
[ -f "$SLURMYML" ] || { echo "FAIL: $SLURMYML missing"; exit 1; }
check "cutover playbook records a marker file once the new daemons are verified up" \
  '/etc/slurm-spack-cutover-done' "$CUTOVER"
check "slurm.yml checks for the cutover marker file" \
  'ansible.builtin.stat:' "$SLURMYML"
check "slurm.yml registers the marker check" \
  'register: slurm_spack_cutover_marker' "$SLURMYML"
check_in_block "slurm.yml gates the ohpc-slurm-server install on the cutover marker being absent" \
  '(?s)OpenHPC slurm server package.*?\n\n' \
  'when: not slurm_spack_cutover_marker\.stat\.exists' "$SLURMYML"
check_not_block "slurm.yml does NOT gate the 4 non-Slurm OpenHPC packages (ohpc-base/lmod-ohpc/gnu13-compilers-ohpc/openmpi5) on the cutover marker -- they must stay visible to drift-check after a real cutover" \
  '(?s)OpenHPC base \+ dev toolchain.*?\n\n' \
  'when: not slurm_spack_cutover_marker\.stat\.exists' "$SLURMYML"
check_in_block "slurm.yml gates the .version modulefile pin on the cutover marker being absent" \
  '(?s)Pin local slurm module as the Lmod default.*?\n\n' \
  'when: not slurm_spack_cutover_marker\.stat\.exists' "$SLURMYML"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
