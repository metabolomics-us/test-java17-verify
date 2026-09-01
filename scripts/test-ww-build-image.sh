#!/usr/bin/env bash
#
# test-ww-build-image.sh — offline tests for ww-build-image.sh (DRY_RUN).
# Locks the WW 4.7 build sequence: import -> dnf --installroot -> configs ->
# chroot post-install -> syncuser -> build. The image must be populated via
# dnf --installroot (NOT wwctl exec, which runs with --build and masks the
# inner command's exit code, so a failed dnf install looks successful).
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

DRY_RUN=1 HEAD_IP=192.168.5.31 DNS="1.2.3.4" SLURM_SPACK_PREFIX=/opt/spack/fake/slurm_spack_prefix \
  "$DIR/ww-build-image.sh" > "$TMP/out.txt" 2>&1 \
  || { echo "FAIL: exited non-zero"; cat "$TMP/out.txt"; exit 1; }
OUT="$TMP/out.txt"

check "imports rocky9 base image"            'wwctl image import .*rockylinux:9 rocky9' "$OUT"
# Live cluster run 2026-08-31: `wwctl image import ... || true` blindly swallowed EVERY
# import failure, not just the harmless "image already exists" one the persistent-chroot
# design (script header) expects on every re-run -- a real failure (that day: a
# transient DNS resolution blip on a LATER, unrelated dnf step, but the blanket `|| true`
# on THIS step meant any future real import failure, e.g. registry auth or network down
# pulling a brand-new image name, would have been silently ignored too, leaving a
# missing/incomplete rootfs behind). Fix: explicitly check for the existing chroot and
# skip re-importing (matches the documented reuse-the-persistent-chroot design) instead
# of relying on wwctl's own "already exists" error being swallowed alongside everything
# else.
check_not "no longer blindly swallows wwctl image import failures with '|| true' (that also hid unrelated real failures, not just the harmless already-exists case)" \
  'wwctl image import.*\|\| true' "$DIR/ww-build-image.sh"
check "explicitly skips re-import when the chroot already exists, so a genuine import failure (network/registry/etc.) is no longer silently swallowed" \
  '\[ "\$\{DRY_RUN:-0\}" = "1" \] \|\| \[ ! -d "\$CHROOT" \]' "$DIR/ww-build-image.sh"
check "installs into rootfs via installroot" 'dnf --installroot=[^ ]*rocky9/rootfs .* install' "$OUT"
check "points dnf at the head's reposdir"    'dnf --installroot=[^ ]*rocky9/rootfs .*--setopt=reposdir=/etc/yum.repos.d' "$OUT"
check "installs base hwloc-libs (unshadowed slurmd lib)" 'hwloc-libs' "$OUT"
check "installs apptainer"                   'apptainer' "$OUT"
check "installs vim-enhanced"                'vim-enhanced' "$OUT"
check "installs beegfs client"               'beegfs-client' "$OUT"
check "installs ignition (disk provisioning)" 'dnf --installroot=[^ ]*rocky9/rootfs .* ignition' "$OUT"
check "post-install runs inside chroot"      'chroot [^ ]*rocky9/rootfs' "$OUT"
check "creates bind + localscratch target dirs" 'mkdir -p /home /scratch /opt/ohpc/pub /localscratch /localscratch2' "$OUT"
check_not "no BeeGFS mount/automount units baked into image" 'WRITE [^:]*/etc/systemd/system/[a-z0-9-]+\.(mount|automount)' "$OUT"
check "purges stale BeeGFS bind units from rootfs" 'rm -f /etc/systemd/system/\{home,scratch,opt-ohpc-pub\}\.mount' "$OUT"
check "installs + enables node_exporter in the image" 'node_exporter' "$OUT"
check "enables core services"                'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client' "$OUT"
check_not "does not enable bind automounts"  'systemctl enable [^;]*automount' "$OUT"
check "configless slurmd points at head"     'conf-server 192\.168\.5\.31' "$OUT"
check "chrony points at head"                'server 192\.168\.5\.31 iburst' "$OUT"
check "beegfs kernel module built for image kernel" 'KDIR=/usr/src/kernels' "$OUT"
check "users synced into image"              'wwctl image syncuser --write rocky9' "$OUT"
check "image built last"                     'wwctl image build rocky9' "$OUT"
# regressions we must never reintroduce:
check_not "no submission-only slurm client pkg" 'ohpc-slurm-client' "$OUT"
check_not "image not populated via wwctl exec"  'wwctl (container|image) exec' "$OUT"
check "compute image appends (not prepends) CVMFS to MODULEPATH" \
  'MODULEPATH=\$\{MODULEPATH:\+\$MODULEPATH:\}/cvmfs/hpc\.ucdavis\.edu' "$OUT"
check_not "compute image no longer prepends CVMFS ahead of MODULEPATH" \
  'MODULEPATH=/cvmfs/hpc\.ucdavis\.edu.*\$\{MODULEPATH:\+:\$MODULEPATH\}' "$OUT"
check "compute image ships the modules autoload profile.d script" \
  '/etc/profile\.d/zzz-hpc-modules-autoload\.sh' "$OUT"
check "compute image autoload script loads the local slurm module" \
  'module load slurm' "$OUT"
# build must come after syncuser
[ "$(grep -n 'syncuser' "$OUT" | head -1 | cut -d: -f1)" -lt \
  "$(grep -n 'image build rocky9' "$OUT" | head -1 | cut -d: -f1)" ] \
  && echo "  ok: syncuser precedes build" || { echo "  FAIL: build before syncuser"; fail=1; }

# HEAD_IP is mandatory
if DRY_RUN=1 DNS=1.2.3.4 HEAD_IP= "$DIR/ww-build-image.sh" >/dev/null 2>&1; then
  echo "  FAIL: missing HEAD_IP did not error"; fail=1
else echo "  ok: missing HEAD_IP errors out"; fi

# Spack-built slurmd baked directly into the image (replaces slurm-slurmd-ohpc; restores
# PR #115's design (as refined by PR #121's own configless fix, before that same PR's
# temporary revert), now pointed at the separate,
# portable-target compute build from PR #122/#123 instead of the single ambiguous
# lookup that used to work when only one Spack Slurm spec existed).
check_not "no longer installs slurm-slurmd-ohpc from dnf" \
  'dnf --installroot=[^ ]*rocky9/rootfs .*slurm-slurmd-ohpc' "$OUT"
# Live boot failure, 2026-09-01: the persistent/incremental chroot (see script header)
# never cleans up a Spack Slurm build copied in by a PREVIOUS run under a different
# resolved SLURM_SPACK_PREFIX. THREE separate ~455MB copies had silently accumulated --
# one of them literally the HEAD's own x86_64_v3 build, which should never be in a
# compute image at all. Bloated the compiled image (4.7G chroot, 1.4G of it stale) enough
# to hit a boot-time "Requested memory not available" failure on node-9's legacy
# BIOS/PXE boot path -- confirmed unrelated to the node's actual installed RAM (245GB).
check "prunes stale Spack Slurm builds from a previous run before copying in the current one" \
  'prune stale Spack Slurm builds under .*rocky9/rootfs/opt/spack/opt/spack' "$OUT"
check "prune logic keeps only the current SLURM_SPACK_PREFIX, discards everything else" \
  '\[ "\$d" = "\$\{CHROOT\}\$\{SLURM_SPACK_PREFIX\}" \] \|\| rm -rf "\$d"' "$DIR/ww-build-image.sh"
# Live regression (2026-09-01): an earlier version of this fix hardcoded
# `-mindepth 2 -maxdepth 2`, which silently matched ZERO directories against the real
# layout (<arch>/<compiler>/slurm-<hash>, 3 levels deep) -- verified live: the chroot
# was still 4.7G with all 3 stale copies after a real image rebuild with that "fix" in
# place. No depth limit at all (matching purely by name) is what was actually verified
# correct against the live chroot.
check "prune find has no hardcoded depth limit (an earlier version's -mindepth 2 -maxdepth 2 silently matched nothing against the real 3-level-deep layout)" \
  'find "\$\{CHROOT\}/opt/spack/opt/spack" -mindepth 1 -type d -iname .slurm-\*.' "$DIR/ww-build-image.sh"
check "prune guards the find with a directory-exists check (not a bare '|| true') so it survives a chroot that has no Spack tree yet without silently swallowing a real rm failure" \
  'elif \[ -d "\$\{CHROOT\}/opt/spack/opt/spack" \]' "$DIR/ww-build-image.sh"
check "copies the Spack-built slurmd binary into the image at a fixed path" \
  'cp .*/sbin/slurmd.*rootfs/usr/sbin/slurmd' "$OUT"
check "mirrors the Spack-built slurmd's lib tree at its own absolute prefix path" \
  'cp -r .*slurm_spack_prefix/lib/\..*rootfs.*slurm_spack_prefix/lib' "$OUT"
# Live boot success, 2026-09-01 (first ever full boot of the Spack slurmd -- no SIGILL,
# no cgroup error, no missing-logdir error): slurmd itself started but immediately
# fatal'd with "Unable to find slurmstepd file at
# .../slurm-26-05-1-1-.../sbin/slurmstepd" -- slurmd looks for its stepd helper at a
# compile-time-baked absolute path under its own original Spack prefix (same class of
# baked-in-absolute-path behavior already documented for the lib/ RPATH mirror above),
# and this script never copied slurmstepd in at all.
check "mirrors slurmstepd at its own absolute prefix path too (slurmd execs it via a compile-time-baked absolute path, same as the lib/ RPATH mirror above)" \
  'cp .*slurm_spack_prefix/sbin/slurmstepd.*rootfs.*slurm_spack_prefix/sbin/slurmstepd' "$OUT"
check "writes a slurmd systemd unit invoking --systemd (etc/slurmd.service.in upstream flag, not -D)" \
  'ExecStart=/usr/sbin/slurmd --systemd' "$OUT"
# PR #121 fixed a live bug where an earlier revision mistakenly uncommented this line,
# making slurmd unconditionally refuse to start (this cluster runs slurmd configless --
# /etc/slurm/slurm.conf never exists on a compute node by design). The ORIGINAL version
# of this check only grep -q'd for the substring, which would have passed whether the
# line was commented out or not -- anchored here so it actually enforces the fix.
check "slurmd unit's ConditionPathExists stays commented out (configless -- PR #121)" \
  '^#ConditionPathExists=/etc/slurm/slurm\.conf' "$OUT"
check_not "slurmd unit's ConditionPathExists is never left uncommented (the exact bug PR #121 fixed)" \
  '^ConditionPathExists=/etc/slurm/slurm\.conf' "$OUT"
check "slurmd unit sets RuntimeDirectory (upstream etc/slurmd.service.in)" \
  'RuntimeDirectory=slurm' "$OUT"
check "slurmd unit sets TasksMax=infinity (@SYSTEMD_TASKSMAX_OPTION@ substitution)" \
  'TasksMax=infinity' "$OUT"
check "still enables slurmd at boot" 'systemctl enable .*slurmd' "$OUT"
# Live node-9 canary reboot (2026-09-01): slurmd failed to even open its own logfile --
# "_log_init: Unable to open logfile /var/log/slurm/slurmd.log: No such file or
# directory". The old slurm-slurmd-ohpc RPM implicitly owned/created this directory as
# part of package installation; nothing recreates it now that we bake in the Spack
# binary directly instead.
check "creates /var/log/slurm (the old RPM implicitly owned this dir; nothing else creates it for the Spack-baked binary)" \
  'mkdir -p [^ ]*rocky9/rootfs/var/log/slurm' "$OUT"

# SLURM_SPACK_PREFIX is mandatory
if DRY_RUN=1 HEAD_IP=192.168.5.31 DNS=1.2.3.4 SLURM_SPACK_PREFIX= "$DIR/ww-build-image.sh" >/dev/null 2>&1; then
  echo "  FAIL: missing SLURM_SPACK_PREFIX did not error"; fail=1
else echo "  ok: missing SLURM_SPACK_PREFIX errors out"; fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
