#!/usr/bin/env bash
#
# ww-build-image.sh — build the single golden compute image (spec §5.6 payoff).
# Runs on the head node as root. Idempotent: re-running re-applies configs and rebuilds.
#
# Warewulf 4.7 (OpenHPC): image rootfs lives at /srv/warewulf/chroots/<name>/rootfs.
# Packages install with `dnf --installroot` from the head (which already has the
# EPEL/OpenHPC/BeeGFS repos) — NOT `wwctl image exec`, which runs with --build and
# masks the inner command's exit code, so a failed `dnf install` looks successful
# and the image is never populated.
#
# Usage:  HEAD_IP=192.168.5.31 DNS="x.x.x.x[ y.y.y.y]" ./scripts/ww-build-image.sh
# Env:    IMAGE=rocky9  DRY_RUN=1 (print instead of execute)
set -euo pipefail

IMAGE="${IMAGE:-rocky9}"
: "${HEAD_IP:?set HEAD_IP (cluster IP of kvm-node-12)}"
: "${DNS:?set DNS (space-separated resolvers, from preflight)}"
CHROOT="/srv/warewulf/chroots/${IMAGE}/rootfs"   # Warewulf 4.7 (OpenHPC) image rootfs path

# On a real run the head must already have these (head Ansible: Task 8 munge, Task 10 connauth)
if [ "${DRY_RUN:-0}" != "1" ]; then
  [ -f /etc/munge/munge.key ]      || { echo "ERROR: /etc/munge/munge.key missing — run head Ansible first" >&2; exit 1; }
  [ -f /etc/beegfs/connauthfile ]  || { echo "ERROR: /etc/beegfs/connauthfile missing — run head Ansible first" >&2; exit 1; }
fi

run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "$@"; else "$@"; fi; }
# write <path-in-chroot> <<EOF ... — in dry-run, echo a marker line with the content
write(){ local p="$1"; local c; c="$(cat)"
  if [ "${DRY_RUN:-0}" = "1" ]; then echo "WRITE ${CHROOT}${p}: ${c}"
  else mkdir -p "$(dirname "${CHROOT}${p}")"; printf '%s\n' "$c" > "${CHROOT}${p}"; fi; }
# inchroot CMD — run a command inside the image via chroot (real exit code, unlike wwctl exec)
inchroot(){ run chroot "$CHROOT" /bin/bash -c "$1"; }

# Bind-mount kernel filesystems so package scriptlets and the kmod build behave.
# Torn down on EXIT and explicitly before the wwctl build (never packed into the image).
unmount_chroot(){ for m in dev/pts dev sys proc; do
  if [ "${DRY_RUN:-0}" = "1" ]; then echo "umount ${CHROOT}/${m}"
  elif mountpoint -q "${CHROOT}/${m}"; then umount "${CHROOT}/${m}" || true; fi; done; }
trap unmount_chroot EXIT
mount_chroot(){ for m in proc sys dev dev/pts; do run mkdir -p "${CHROOT}/${m}"; done
  if [ "${DRY_RUN:-0}" = "1" ]; then for m in proc sys dev dev/pts; do echo "mount ${CHROOT}/${m}"; done; return; fi
  mountpoint -q "${CHROOT}/proc"    || mount -t proc  proc     "${CHROOT}/proc"
  mountpoint -q "${CHROOT}/sys"     || mount -t sysfs sys      "${CHROOT}/sys"
  mountpoint -q "${CHROOT}/dev"     || mount --bind   /dev     "${CHROOT}/dev"
  mountpoint -q "${CHROOT}/dev/pts" || mount --bind   /dev/pts "${CHROOT}/dev/pts"; }

# 1. Base image (populates the rootfs from the OCI image). Only import when this image
# doesn't already exist: wwctl refuses (exit 1) to import over an existing image name
# without --force/--update, which is expected on every re-run of this idempotent script
# (see header) -- but blindly swallowing that with `|| true` (former behavior) also
# swallowed any OTHER real import failure (network down, registry auth, ...), silently
# leaving a missing/incomplete rootfs behind instead of failing loudly. Checking first
# makes the "reuse the persistent chroot" behavior explicit instead of relying on
# wwctl's own error being ignored.
if [ "${DRY_RUN:-0}" = "1" ] || [ ! -d "$CHROOT" ]; then
  run wwctl image import "docker://ghcr.io/warewulf/warewulf-rockylinux:9" "$IMAGE"
else
  echo "image '$IMAGE' already exists at $CHROOT — reusing (not re-importing)" >&2
fi
if [ "${DRY_RUN:-0}" != "1" ] && [ ! -d "$CHROOT" ]; then
  echo "ERROR: image import failed — $CHROOT does not exist" >&2; exit 1
fi

# 2. Packages installed from the head's repos straight into the rootfs.
#    reposdir=/etc/yum.repos.d is REQUIRED: dnf --installroot otherwise reads repos
#    from INSIDE the rootfs (only the OCI Rocky repos), missing OpenHPC/EPEL — so
#    ohpc-base-compute/lmod-ohpc/apptainer would be "no match".
#    The slurmd daemon itself is NOT installed here — see "3b" below, which bakes in
#    the Spack-built binary instead of the ohpc-slurm-slurmd-ohpc RPM.
#    MPI toolchain (gnu13/openmpi5/ucx) is NOT baked in — it arrives via the shared
#    /opt/ohpc/pub (BeeGFS), same tree the head installs. Lmod in the image reads it.
mount_chroot
# ignition provides the dracut 30ignition module so Warewulf's on-boot disk
# provisioning (swap/scratch partitions per the node's registered layout) runs.
# Without it the "Ignition warewulf (disks)" step is silently skipped
# (ConditionPathExists=/usr/lib/dracut/modules.d/30ignition/ignition unmet).
# git is required at RUN time, not build time: the aggregator builds a Python
# venv on the compute node and pip-installs masscube straight from its GitHub
# URL, so pip shells out to git. Without it every Java job dies in Spring
# startup with "Failed to install packages" -> "Cannot find command 'git'",
# which reads like an application bug rather than a missing compute package.
# hive's compute nodes carry /usr/bin/git; this keeps the image at parity.
run dnf --installroot="$CHROOT" --setopt=reposdir=/etc/yum.repos.d --releasever=9 -y install \
  kernel ohpc-base-compute hwloc-libs munge lmod-ohpc chrony \
  apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make ignition \
  vim-enhanced cvmfs git dbus-libs pmix-ohpc \
  docker-ce docker-ce-cli containerd.io slirp4netns
# slirp4netns: rootless Docker's network backend. Without it the per-project Docker CI
# agent exits at start ("missing rootless Docker prerequisite: slirp4netns"); it flapped
# on kvm-node-7 for this reason (2026-12-09).
# pmix-ohpc provides /opt/ohpc/admin/pmix/lib/libpmix.so.2, which the Spack slurmd's
# mpi/pmix plugin dlopens. slurm.conf sets MpiDefault=pmix, so this plugin loads for
# EVERY step (even a plain `srun hostname`); without libpmix, slurmstepd init fails
# ("can not load PMIx library" -> "mpi_conf_send_stepd ... plugin_id=106 ... not compiled
# into slurmd") and the step launch times out on the srun side. The Spack build used pmix
# as a buildable:false external at that exact OpenHPC prefix, so the runtime lib must be
# present there too (confirmed on kvm-node-3, 2026-10-06). libpmix itself only needs hwloc
# (hwloc-libs, already installed).
#
# dbus-libs provides libdbus-1.so.3, which the Spack slurmd's cgroup/v2 plugin
# (cgroup_v2.so) dlopens at startup — slurm.conf uses cgroup, so this plugin ALWAYS
# loads, and without the lib slurmd dies ("cannot create cgroup context for cgroup/v2" ->
# "slurmd initialization failed"). The OpenHPC slurmd RPM would have pulled dbus in; the
# baked Spack binary (3b) does not, so it must be installed explicitly. (The hdf5/mariadb
# libs the other Spack plugins reference are NOT needed: slurm.conf sets no hdf5 profile
# and the mysql accounting plugins run only on the head, so slurmd never dlopens them.)

# 3. Cluster auth + identity
run mkdir -p "${CHROOT}/etc/munge" "${CHROOT}/etc/beegfs"
run cp /etc/munge/munge.key "${CHROOT}/etc/munge/munge.key"
inchroot "chown munge:munge /etc/munge/munge.key && chmod 0400 /etc/munge/munge.key"
run cp /etc/beegfs/connauthfile "${CHROOT}/etc/beegfs/connauthfile"
inchroot "chmod 0400 /etc/beegfs/connauthfile"

# 3a. SlurmUser identity. slurm.conf sets SlurmUser=slurm; slurmd refuses to start
# ("Invalid user for SlurmUser slurm, ignored" -> "fatal: Unable to process configuration
# file") if that account is absent. The OpenHPC ohpc-slurm-slurmd-ohpc RPM used to create
# it, but 3b bakes in the Spack slurmd binary instead (no RPM post-install useradd), so the
# user was never created in the image — a freshly reimaged node-3 hit exactly this on the
# 2026-10-06 rebuild. Create a system slurm group+user with the SAME uid/gid as the head
# (read live from the head this script runs on, so controller and nodes always agree).
SLURM_UID="$(getent passwd slurm | cut -d: -f3 || true)"; SLURM_GID="$(getent group slurm | cut -d: -f3 || true)"
# A dry run has to work on a host with no slurm account (CI agents): getent exits 2 for a
# missing name and pipefail would otherwise kill the script before it prints anything.
# Placeholder ids are DRY_RUN only; a real build still hard-fails on the guard below.
if [ "${DRY_RUN:-0}" = "1" ]; then SLURM_UID="${SLURM_UID:-990}"; SLURM_GID="${SLURM_GID:-990}"; fi
: "${SLURM_UID:?slurm user must exist on the head before building the image (run the head role first)}"
inchroot "getent group slurm  >/dev/null || groupadd -r -g ${SLURM_GID} slurm; \
          getent passwd slurm >/dev/null || useradd -r -u ${SLURM_UID} -g ${SLURM_GID} \
            -d /var/lib/slurm -s /sbin/nologin -c 'Slurm workload manager' slurm; \
          install -d -o slurm -g slurm -m 0755 /var/lib/slurm /var/spool/slurmd"

# 3b. Spack-built slurmd (26-05-1-1, matches hive -- see docs/superpowers/sdd/
#     2026-08-19-slurm-spack-version-parity/ and docs/runbooks/
#     slurm-spack-build-notes.md). Baked directly into the image, same as
#     every other binary here -- NOT BeeGFS-shared, for the same
#     boot-ordering reason documented in memory
#     slurmd-deps-on-beegfs-opt-ohpc.md (a BeeGFS-dependent slurmd fails if
#     the mount isn't up yet at boot).
#
# The binary itself is copied to the fixed /usr/sbin/slurmd path so the
# systemd unit's ExecStart doesn't need to know the current Spack build
# hash. Its lib/ tree (libslurmfull.so + every lib/slurm/*.so plugin) is
# instead MIRRORED at its own original absolute Spack prefix path inside
# the chroot -- not flattened into e.g. /usr/lib64 -- because slurmd's ELF
# RPATH *and* its compiled-in default PluginDir (see `man slurm.conf`:
# "PluginDir ... The default value is the prefix given at configure time +
# '/lib/slurm'") are both baked in as literal absolute paths at build time;
# copying the executable elsewhere does not change what path it looks for
# internally. Mirroring the prefix path is what makes both resolve
# correctly with zero slurm.conf or ld.so.conf changes -- confirmed via
# `readelf`/`strings` against the real built binary on kvm-node-12
# (2026-08-20; see task-5-report.md). Unaffected by which Spack target this
# prefix was built for (2026-08-31 rewire, PR #122/#123's compute-targeted
# build) -- RPATH/PluginDir are about the install PREFIX path, not -march.
#
# Runtime dependency-closure investigation (2026-08-20, see task-5-report.md
# for full detail): `ldd` against slurmd itself and every lib/slurm/*.so on
# kvm-node-12 shows slurmd needs libhwloc.so.15 (this cluster's slurm.conf
# sets MpiDefault=pmix, so mpi_pmix_v4.so/mpi_pmix.so load too, pulling in
# libhwloc.so.15/libxml2.so.2/liblzma.so.5 the same way) plus libmunge.so.2
# and libjson-c.so.5 -- all from SEPARATE Spack package prefixes, not under
# slurm's own lib/. hwloc-libs and munge are already in the dnf install
# list above (hwloc-libs is the exact fix from slurmd-deps-on-beegfs-opt-
# ohpc.md), and libxml2/xz-libs(liblzma)/json-c are already pulled into
# this image as base-OS dependencies of packages already installed
# (apptainer, autofs, systemd/rpm, fontconfig, etc.) -- confirmed via
# `dnf repoquery --whatrequires` against the actual built image rootfs,
# independent of slurm-slurmd-ohpc's removal.
#
# IMPORTANT, revised 2026-08-20 (review round 1 -- see task-5-fix-round-1-
# report.md): those packages being *present* in /usr/lib64 is necessary but
# NOT sufficient. `readelf -d` on the real slurmd/mpi_pmix_v4.so shows an
# old-style DT_RPATH (not DT_RUNPATH), and per glibc's documented dynamic-
# linker search order, DT_RPATH is consulted BEFORE /etc/ld.so.cache, not
# after -- it is not a fallback. That RPATH's own entry list includes
# `/opt/ohpc/pub/libs/hwloc/lib`, which is the exact BeeGFS-automount path
# memory slurmd-deps-on-beegfs-opt-ohpc.md / PR #22 already fixed this
# dependency away from once, for the old RPM-built slurmd (which did not
# carry an embedded Spack-style RPATH). Whether the dynamic linker's
# per-entry miss/hit behavior against a down-but-automount-configured
# BeeGFS mount at that RPATH entry resolves quickly and falls through to
# the /usr/lib64 hwloc-libs copy, or stalls/errors slurmd startup, is NOT
# verified here -- it requires a live boot test, out of scope for this
# task. TODO (Task 7 rollout): before/during the controller cutover
# rollout, repeat the original node-9 "BeeGFS down" boot verification
# (slurmd-deps-on-beegfs-opt-ohpc.md) specifically against this Spack-built
# slurmd binary, to confirm libhwloc.so.15/libxml2.so.2/liblzma.so.5
# resolution doesn't hang or fail when the BeeGFS automount is down at
# boot. Treat this as an open risk until that test is run, not a closed
# one. ALSO STILL OPEN (2026-08-31, PR #122's TODO): pmix/hwloc/ucx below
# are buildable:false externals -- target= never constrained their codegen,
# only Slurm's/munge's own. Spot-check before treating either risk closed.
#
# Two plugins' deps are deliberately NOT added here regardless: accounting_
# storage_mysql.so/jobcomp_mysql.so need mariadb/openssl, but those run in
# slurmdbd/slurmctld (head-side), never in slurmd; compress_lz4.so needs
# liblz4, which genuinely is NOT in this image, but CompressType isn't
# configured (default compress/none) so that plugin is never loaded -- add
# the `lz4` package here first if that ever changes.
: "${SLURM_SPACK_PREFIX:?set SLURM_SPACK_PREFIX (output of: source /opt/spack/share/spack/setup-env.sh; spack location -i slurm@26-05-1-1 target=x86_64_v2)}"

# Prune any stale Spack Slurm build a PREVIOUS run of this script copied in under a
# different resolved SLURM_SPACK_PREFIX (e.g. before the target=/+cgroup split existed,
# or after a later variant/target change bumped the hash). The persistent/incremental
# chroot (see script header) never cleans these up on its own -- confirmed live,
# 2026-09-01: THREE separate ~455MB copies had silently accumulated here over time, one
# of them literally the HEAD's own x86_64_v3 build (which should never be in a compute
# image at all -- that one only ever backs slurmctld/slurmdbd, running on the head
# itself). Bloated the compiled image (4.7G chroot, 1.4G of it stale Spack Slurm copies)
# enough to hit a boot-time "Requested memory not available" failure on node-9's legacy
# BIOS/PXE boot path -- confirmed unrelated to the node's actual installed RAM (245GB).
if [ "${DRY_RUN:-0}" = "1" ]; then
  echo "prune stale Spack Slurm builds under ${CHROOT}/opt/spack/opt/spack (keep only ${SLURM_SPACK_PREFIX})"
elif [ -d "${CHROOT}/opt/spack/opt/spack" ]; then
  # `find` on a path that turns out not to exist returns non-zero; under this script's
  # `set -euo pipefail`, that would abort the whole build (verified: `find /nope | while
  # read; do :; done` exits 1 under pipefail even though the loop body itself is a
  # no-op) -- guarded above with the `[ -d ... ]` check instead of a bare `|| true` so a
  # genuine failure inside the loop (e.g. a permissions error on `rm -rf`) still surfaces.
  # No -mindepth/-maxdepth: the real layout is <arch>/<compiler>/slurm-<hash> (3 levels
  # under opt/spack/opt/spack, e.g. linux-rocky9-x86_64_v2/gcc-13.2.0/slurm-26-05-1-1-...)
  # -- an earlier version of this fix hardcoded -mindepth 2 -maxdepth 2 (2 levels),
  # verified live to silently match ZERO directories, making that "fix" a complete no-op
  # (confirmed: the chroot was still 4.7G with all 3 stale copies after a real rebuild).
  # Matching by name only, at any depth, is also robust to a future compiler-version
  # bump changing the middle path segment.
  find "${CHROOT}/opt/spack/opt/spack" -mindepth 1 -type d -iname 'slurm-*' | while read -r d; do
    [ "$d" = "${CHROOT}${SLURM_SPACK_PREFIX}" ] || rm -rf "$d"
  done
fi

run mkdir -p "${CHROOT}/usr/sbin" "${CHROOT}${SLURM_SPACK_PREFIX}/lib" "${CHROOT}${SLURM_SPACK_PREFIX}/sbin"
run cp "${SLURM_SPACK_PREFIX}/sbin/slurmd" "${CHROOT}/usr/sbin/slurmd"
run cp -r "${SLURM_SPACK_PREFIX}/lib/." "${CHROOT}${SLURM_SPACK_PREFIX}/lib/"
# slurmd execs slurmstepd (its job-step helper) via a compile-time-baked absolute path
# under its OWN original Spack prefix -- same class of baked-in-absolute-path behavior
# as the lib/ RPATH mirror above, confirmed live: slurmd started (first ever full boot
# of the Spack slurmd, 2026-09-01 -- no SIGILL, no cgroup error, no missing-logdir
# error) but immediately fatal'd with "Unable to find slurmstepd file at
# .../sbin/slurmstepd" since this script never copied it in at all. Only slurmstepd is
# needed here (sackd/slurmctld/slurmdbd in the same sbin/ are head-side only).
run cp "${SLURM_SPACK_PREFIX}/sbin/slurmstepd" "${CHROOT}${SLURM_SPACK_PREFIX}/sbin/slurmstepd"

# The old slurm-slurmd-ohpc RPM implicitly owned/created this directory as part of
# package installation. Nothing does that for a Spack binary baked in directly --
# without it, slurmd fails immediately: "_log_init: Unable to open logfile
# /var/log/slurm/slurmd.log: No such file or directory" (found live on node-9's first
# real canary reboot, 2026-09-01).
run mkdir -p "${CHROOT}/var/log/slurm"

# etc/slurmd.service.in (verbatim upstream content captured in
# docs/runbooks/slurm-spack-build-notes.md), with the same @sbindir@ ->
# /usr/sbin/slurmd (the fixed path above, not the Spack prefix -- this image
# bakes a standalone binary+libs, unlike the head which runs slurmctld in
# place from its Spack prefix) and @SYSTEMD_TASKSMAX_OPTION@ -> TasksMax=infinity
# substitutions Task 2 applied to slurmctld.service.j2. UNLIKE slurmctld.service.j2,
# ConditionPathExists is left commented out (upstream's own default): this
# image runs slurmd configless (see SLURMD_OPTIONS="--conf-server" below) so
# /etc/slurm/slurm.conf never exists locally on a compute node by design --
# uncommenting this, as an earlier revision of this script mistakenly did by
# analogy with the head's slurmctld unit, makes slurmd unconditionally refuse
# to start on every boot (PR #121 fixed a live recurrence of exactly this).
write /etc/systemd/system/slurmd.service <<'EOF'
[Unit]
Description=Slurm node daemon
After=munge.service network-online.target remote-fs.target sssd.service
Wants=network-online.target
#ConditionPathExists=/etc/slurm/slurm.conf

[Service]
Type=notify
EnvironmentFile=-/etc/sysconfig/slurmd
EnvironmentFile=-/etc/default/slurmd
RuntimeDirectory=slurm
RuntimeDirectoryMode=0755
ExecStart=/usr/sbin/slurmd --systemd $SLURMD_OPTIONS
ExecReload=/bin/kill -HUP $MAINPID
KillMode=process
LimitNOFILE=131072
LimitMEMLOCK=infinity
LimitSTACK=infinity
Delegate=yes
TasksMax=infinity

# Uncomment the following lines to disable logging through journald.
# NOTE: It may be preferable to set these through an override file instead.
#StandardOutput=null
#StandardError=null

[Install]
WantedBy=multi-user.target
EOF

# 4. Configless slurmd -> head
write /etc/sysconfig/slurmd <<EOF
SLURMD_OPTIONS="--conf-server ${HEAD_IP}"
EOF

# 5. Time + DNS (static resolv.conf; stop NetworkManager rewriting it)
write /etc/chrony.conf <<EOF
server ${HEAD_IP} iburst
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
EOF
{ for d in $DNS; do echo "nameserver $d"; done; } | write /etc/resolv.conf
write /etc/NetworkManager/conf.d/90-dns-none.conf <<EOF
[main]
dns=none
EOF

# 6. BeeGFS client config + mounts (units tolerate the storage tier being down)
inchroot "/opt/beegfs/sbin/beegfs-setup-client -m $HEAD_IP"
# connMsgLongTimeout was added to the config template in newer BeeGFS userspace packages
# but is not recognized by the 7.4.6 kernel module — remove it to prevent mount failure.
inchroot "sed -i '/^connMsgLongTimeout/d' /etc/beegfs/beegfs-client.conf"
inchroot "sed -i 's|^connAuthFile.*|connAuthFile = /etc/beegfs/connauthfile|' /etc/beegfs/beegfs-client.conf /etc/beegfs/beegfs-helperd.conf"
# Storage-target offline-detection timeout — keep in sync with group_vars beegfs_target_offline_timeout_secs (200).
inchroot "sed -i 's|^sysTargetOfflineTimeoutSecs.*|sysTargetOfflineTimeoutSecs = 200|' /etc/beegfs/beegfs-client.conf"
# TCP retransmit tuning: lower from the 924s default (tcp_retries2=15) so a stuck TCP connection
# to a hard-powered-off storage node gives up in ~100s. Without this, clients stall until TCP
# times out (~600s observed) even though mgmtd switches the buddy group at sysTargetOfflineTimeoutSecs
# (200s). With tcp_retries2=8 the stall is bounded at ~200s (mgmtd detection), not ~600s.
write /etc/sysctl.d/90-beegfs-ha.conf <<EOF
net.ipv4.tcp_retries2 = 8
EOF
write /etc/beegfs/beegfs-mounts.conf <<EOF
/mnt/beegfs /etc/beegfs/beegfs-client.conf
EOF
# BeeGFS shared trees (/home, /scratch, /opt/ohpc/pub) are NOT defined in the image.
# They are Warewulf default-profile fstab resources (scripts/ww-set-shared-mounts.sh),
# rendered into each node's /etc/fstab by the fstab overlay and turned into _netdev
# automount units by systemd-fstab-generator. The image only needs the mountpoints to
# exist and the beegfs client enabled (below).
inchroot "mkdir -p /home /scratch /opt/ohpc/pub /localscratch /localscratch2 /quobyte"
inchroot "ln -sfn /mnt/beegfs/bulk /quobyte/metabolomicsgrp"
# Purge any stale hand-written bind units from earlier image builds. The chroot rootfs
# is persistent, so units this script no longer writes would otherwise linger in
# /etc/systemd/system and SHADOW the fstab-generator's _netdev units (/etc/ outranks
# /run/systemd/generator), reintroducing the boot ordering cycle. Idempotent: -f.
inchroot 'rm -f /etc/systemd/system/{home,scratch,opt-ohpc-pub}.mount \
  /etc/systemd/system/{home,scratch,opt-ohpc-pub}.automount \
  /etc/systemd/system/multi-user.target.wants/{home,scratch,opt-ohpc-pub}.mount \
  /etc/systemd/system/multi-user.target.wants/{home,scratch,opt-ohpc-pub}.automount'

# Trigger the shared-tree automounts at boot so they are mounted HOST-WIDE before any job.
# Slurm runs jobs contained (PrologFlags=contain): a contained task inherits already-mounted
# filesystems but CANNOT trigger a fresh x-systemd.automount, so the first job to touch a
# not-yet-mounted bind (typically /scratch — /home & /opt/ohpc/pub get triggered by login/
# modulefiles at boot) fails with EPERM. This oneshot accesses all three after beegfs-client,
# turning the lazy automounts into real mounts so contained jobs inherit them. timeout-guarded
# so a storage outage can't hang boot (the binds are nofail anyway).
write /etc/systemd/system/beegfs-shared-mounts-trigger.service <<EOF
[Unit]
Description=Trigger BeeGFS shared bind automounts (so contained Slurm jobs inherit them)
After=beegfs-client.service
Wants=beegfs-client.service
ConditionPathIsMountPoint=/mnt/beegfs
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'for d in /home /scratch /opt/ohpc/pub; do timeout 20 ls "\$d" >/dev/null 2>&1 || true; done'
[Install]
WantedBy=multi-user.target
EOF

# 6b. node_exporter (Prometheus node metrics) — upstream static binary (no rpm in repos)
NE_VERSION="1.8.2"
NE_TARBALL="node_exporter-${NE_VERSION}.linux-amd64.tar.gz"
NE_URL="https://github.com/prometheus/node_exporter/releases/download/v${NE_VERSION}/${NE_TARBALL}"
# Skip download if the binary is already in the chroot (idempotent — head may lack github.com access).
if [ "${DRY_RUN:-0}" = "1" ] || [ ! -f "${CHROOT}/usr/local/bin/node_exporter" ]; then
  run curl -fsSL -o "/tmp/${NE_TARBALL}" "$NE_URL"
  run tar -xzf "/tmp/${NE_TARBALL}" -C /tmp
  run install -m 0755 "/tmp/node_exporter-${NE_VERSION}.linux-amd64/node_exporter" "${CHROOT}/usr/local/bin/node_exporter"
fi
run mkdir -p "${CHROOT}/var/lib/node_exporter/textfile_collector"
write /etc/systemd/system/node_exporter.service <<EOF
[Unit]
Description=Prometheus node_exporter
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/local/bin/node_exporter --collector.textfile.directory=/var/lib/node_exporter/textfile_collector
Restart=on-failure
User=root
[Install]
WantedBy=multi-user.target
EOF

# 6c. CVMFS client config — mounts hpc.ucdavis.edu via autofs on compute nodes.
#     The CVMFS repo on the head (from roles/head/tasks/cvmfs.yml) makes `cvmfs`
#     available to dnf --installroot above. Key + config mirror roles/head/tasks/cvmfs.yml.
#     NOTE: Spack modules are x86_64_v3 (AVX2) — use conda/* modules on G7 nodes.
#     NOTE: Spack modules also need glibc 2.35 (Ubuntu 22.04); the image runs Rocky 9
#     (glibc 2.34), so e.g. spack's python fails with "GLIBC_2.35 not found" here too.
#     Use `module load conda/base/latest` instead.
run mkdir -p "${CHROOT}/etc/cvmfs/keys/hpc.ucdavis.edu"
run cp "$(dirname "$0")/../ansible/roles/head/files/cvmfs-hpc.ucdavis.edu.pub" \
  "${CHROOT}/etc/cvmfs/keys/hpc.ucdavis.edu/hpc.ucdavis.edu.pub"
inchroot "chmod 644 /etc/cvmfs/keys/hpc.ucdavis.edu/hpc.ucdavis.edu.pub"

write /etc/cvmfs/config.d/hpc.ucdavis.edu.conf <<'EOF'
CVMFS_SERVER_URL="http://software.hpc.ucdavis.edu/cvmfs/@fqrn@"
CVMFS_KEYS_DIR=/etc/cvmfs/keys/hpc.ucdavis.edu
CVMFS_CLAIM_OWNERSHIP=no
EOF

write /etc/cvmfs/default.local <<'EOF'
CVMFS_HTTP_PROXY=DIRECT
CVMFS_QUOTA_LIMIT=10000
CVMFS_CACHE_BASE=/var/cache/cvmfs
CVMFS_CONFIG_REPOSITORY=
EOF

inchroot "cvmfs_config setup"

# /var/run/cvmfs is needed for the cvmfs2 loader socket. On a Warewulf tmpfs root
# /var/run is ephemeral — the directory must be created at every boot via tmpfiles.d.
# The CVMFS RPM ships no tmpfiles.d entry on RHEL, so we add one.
write /usr/lib/tmpfiles.d/cvmfs.conf <<'EOF'
d /var/run/cvmfs 0755 root root -
EOF

# Pre-mount CVMFS repositories at boot so Slurm-contained tasks inherit the mount.
# PrologFlags=contain creates a private mount namespace per job; autofs cannot trigger
# a new FUSE mount inside that namespace. Same pattern as beegfs-shared-mounts-trigger.
write /etc/systemd/system/cvmfs-premount.service <<'EOF'
[Unit]
Description=Pre-mount CVMFS repos so contained Slurm jobs inherit them
After=autofs.service
Wants=autofs.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'timeout 30 ls /cvmfs/hpc.ucdavis.edu >/dev/null 2>&1 || true'
[Install]
WantedBy=multi-user.target
EOF

# Drop the old pre-lmod filename if a prior image build left it behind.
if [ "${DRY_RUN:-0}" = "1" ]; then echo "RM ${CHROOT}/etc/profile.d/cvmfs-modules.sh"
else rm -f "${CHROOT}/etc/profile.d/cvmfs-modules.sh"; fi

# Filename is prefixed "zz-" so it sorts after lmod.sh: /etc/profile.d/*.sh runs
# alphabetically, and lmod.sh unconditionally does `export MODULEPATH=...`,
# which would otherwise clobber any MODULEPATH set before it ran.
#
# CVMFS paths are APPENDED, never prepended, so any locally installed module
# (e.g. slurm/25.11.4, shipped on shared /opt/ohpc/pub by the head's Ansible run —
# see roles/head/tasks/slurm.yml) is found first by Lmod's "Find First Rule" on a
# name clash. Getting this backwards let `module load slurm` silently resolve to
# CVMFS's spack-built slurm/26-05-1-1 — a different wire protocol than this
# cluster's local slurmctld, causing "Insane message length" errors.
write /etc/profile.d/zz-cvmfs-modules.sh <<'EOF'
# UC Davis HPCCF module stack via CVMFS (hpc.ucdavis.edu)
# Spack modules: built for x86_64_v3 (AVX2) — head only; use conda/* on G7 compute nodes
# Spack modules also need glibc 2.35 (Ubuntu 22.04); this cluster runs Rocky 9
# (glibc 2.34), so e.g. spack's python fails with "GLIBC_2.35 not found" on
# every node, head included. Use `module load conda/base/latest` instead.
if [ -d /cvmfs/hpc.ucdavis.edu ]; then
  export MODULEPATH=${MODULEPATH:+$MODULEPATH:}/cvmfs/hpc.ucdavis.edu/sw/spack/modulefiles/main/linux-ubuntu22.04-x86_64_v3/core:/cvmfs/hpc.ucdavis.edu/sw/spack/modulefiles/main/linux-ubuntu22.04-x86_64_v3/general:/cvmfs/hpc.ucdavis.edu/sw/spack/modulefiles/main/linux-ubuntu22.04-x86_64_v3/lang:/cvmfs/hpc.ucdavis.edu/sw/spack/modulefiles/system:/cvmfs/hpc.ucdavis.edu/sw/modulefiles:/cvmfs/hpc.ucdavis.edu/sw/conda/modulefiles
fi
EOF

# Mirrors hive's (UC Davis HPCCF) /etc/profile.d/modules.sh auto-load pattern, but
# pointed at the LOCAL fiehnlab modules (see roles/head/tasks/slurm.yml, which ships
# the local slurm modulefile on shared /opt/ohpc/pub). Filename sorts after
# zz-cvmfs-modules.sh (zzz > zz-) so MODULEPATH is fully set up first. Skips root and
# skips inside Slurm job steps, same guard hive's own modules.sh uses.
write /etc/profile.d/zzz-hpc-modules-autoload.sh <<'EOF'
# Auto-load the local Slurm + OpenMPI modules on login, matching hive's UX.
if [ -n "${SLURM_NODELIST:-}" ] || [ -n "${PBS_NODEFILE:-}" ]; then
  return 2>/dev/null || exit 0
fi
if [ "$(id -u)" -ne 0 ] && command -v module >/dev/null 2>&1; then
  module is-avail slurm    && ! module is-loaded slurm    && module load slurm
  module is-avail gnu13    && ! module is-loaded gnu13    && module load gnu13
  module is-avail openmpi5 && ! module is-loaded openmpi5 && module load openmpi5
fi
EOF

# 7. Build beegfs kernel module against the IMAGE kernel (not the head's),
#    then disable on-boot autobuild so nodes never need gcc at runtime.
inchroot '
  KVER=$(rpm -q kernel --qf "%{VERSION}-%{RELEASE}.%{ARCH}\n" | sort -V | tail -1)
  make -j -C /opt/beegfs/src/client/client_module_7/build KDIR=/usr/src/kernels/$KVER || exit 1
  install -D /opt/beegfs/src/client/client_module_7/build/beegfs.ko \
    /lib/modules/$KVER/extra/beegfs.ko
  depmod -a $KVER
  sed -i "s/^buildEnabled.*/buildEnabled=false/" /etc/beegfs/beegfs-client-autobuild.conf || true'

# 8. Services
# Docker Engine on the compute nodes, for the few workloads that need a real daemon
# (the Woodpecker Docker agent). Apptainer stays the default runtime. The nodes are
# stateless (root is RAM), so images and layers MUST NOT live under /var/lib/docker:
# data-root goes to the node's local NVMe, and the daemon waits for that mount.
# Same live-restore setting as roles/docker on the head.
write /etc/docker/daemon.json <<'EOF'
{"live-restore": true, "data-root": "/localscratch/docker"}
EOF
write /etc/systemd/system/docker.service.d/localscratch.conf <<'EOF'
[Unit]
RequiresMountsFor=/localscratch
EOF
# Node accounts come from the users overlay, so the "docker" group the package
# unit names does not exist and docker.socket dies with status=216/GROUP.
write /etc/systemd/system/docker.socket.d/group.conf <<'EOF'
[Socket]
SocketGroup=root
EOF
inchroot 'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client node_exporter beegfs-shared-mounts-trigger autofs cvmfs-premount docker; systemctl disable firewalld 2>/dev/null || true'

# Disable SELinux in the image. Warewulf boots nodes from tmpfs (rootfs), which has no
# xattr support. With SELinux=enforcing, dbus-broker can't label its socket and crashes,
# taking down NetworkManager and the entire boot. Permissive/disabled is safe here since
# all access control happens at the head (Slurm, SSH, BeeGFS auth).
inchroot "sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/selinux/config"

# 9. Tear down chroot mounts before packing the image.
unmount_chroot
trap - EXIT

# 10. Final build. Cluster users are NOT baked in — they ship via the 'users' runtime overlay
#     (scripts/render-users-overlay.py + roles/users), so they propagate live without an image rebuild.
run wwctl image build "$IMAGE"
echo "image '$IMAGE' built. nodes pick it up on next PXE boot." >&2
