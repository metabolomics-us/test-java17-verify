#!/usr/bin/env bash
#
# ww-build-image.sh — build the single golden compute image (spec §5.6 payoff).
# Runs on the head node as root. Idempotent: re-running re-applies configs and rebuilds.
#
# Usage:  HEAD_IP=192.168.5.31 DNS="x.x.x.x[ y.y.y.y]" ./scripts/ww-build-image.sh
# Env:    IMAGE=rocky9  DRY_RUN=1 (print instead of execute)
set -euo pipefail

IMAGE="${IMAGE:-rocky9}"
: "${HEAD_IP:?set HEAD_IP (cluster IP of kvm-node-12)}"
: "${DNS:?set DNS (space-separated resolvers, from preflight)}"
OHPC_RPM="${OHPC_RPM:-https://repos.openhpc.community/OpenHPC/3/EL_9/x86_64/ohpc-release-3-1.el9.x86_64.rpm}"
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

# 1. Base image
run wwctl container import "docker://ghcr.io/warewulf/warewulf-rockylinux:9" "$IMAGE" || true

# 2. Repos inside the chroot (EPEL, OpenHPC, BeeGFS — beegfs repo copied from head)
run wwctl container exec "$IMAGE" /bin/bash -c "dnf -y install epel-release && dnf -y install ${OHPC_RPM}"
run cp /etc/yum.repos.d/beegfs.repo "${CHROOT}/etc/yum.repos.d/beegfs.repo"

# 3. Packages: kernel + slurm client (configless) + lmod + apptainer + beegfs client + chrony
#    MPI toolchain (gnu13/openmpi5/ucx) is NOT baked in — it arrives via the shared
#    /opt/ohpc/pub (BeeGFS), same tree the head installs. Lmod in the image reads it.
run wwctl container exec "$IMAGE" /bin/bash -c "dnf -y install kernel ohpc-base-compute ohpc-slurm-client munge lmod-ohpc chrony apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make"

# 4. Cluster auth + identity
run mkdir -p "${CHROOT}/etc/munge" "${CHROOT}/etc/beegfs"
run cp /etc/munge/munge.key "${CHROOT}/etc/munge/munge.key"
run wwctl container exec "$IMAGE" /bin/bash -c "chown munge:munge /etc/munge/munge.key && chmod 0400 /etc/munge/munge.key"
run cp /etc/beegfs/connauthfile "${CHROOT}/etc/beegfs/connauthfile"
run wwctl container exec "$IMAGE" /bin/bash -c "chmod 0400 /etc/beegfs/connauthfile"

# 5. Configless slurmd -> head
write /etc/sysconfig/slurmd <<EOF
SLURMD_OPTIONS="--conf-server ${HEAD_IP}"
EOF

# 6. Time + DNS (static resolv.conf; stop NetworkManager rewriting it)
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

# 7. BeeGFS client config + mounts (units tolerate the storage tier being down)
run wwctl container exec "$IMAGE" /bin/bash -c "/opt/beegfs/sbin/beegfs-setup-client -m $HEAD_IP"
run wwctl container exec "$IMAGE" /bin/bash -c "sed -i 's|^connAuthFile.*|connAuthFile = /etc/beegfs/connauthfile|' /etc/beegfs/beegfs-client.conf /etc/beegfs/beegfs-helperd.conf"
write /etc/beegfs/beegfs-mounts.conf <<EOF
/mnt/beegfs /etc/beegfs/beegfs-client.conf
EOF
for m in "home /home" "scratch /scratch" "opt-ohpc-pub /opt/ohpc/pub"; do
  sub="${m%% *}"; where="${m##* }"
  unit="$(echo "${where#/}" | tr '/' '-').mount"
  write "/etc/systemd/system/${unit}" <<EOF
[Unit]
Requires=beegfs-client.service
After=beegfs-client.service
[Mount]
What=/mnt/beegfs/${sub}
Where=${where}
Type=none
Options=bind
[Install]
WantedBy=multi-user.target
EOF
done
# bind-mount targets must exist in the image or the .mount units fail to activate
run wwctl container exec "$IMAGE" /bin/bash -c "mkdir -p /home /scratch /opt/ohpc/pub"

# 8. Build beegfs kernel module against the IMAGE kernel (not the head's),
#    then disable on-boot autobuild so nodes never need gcc at runtime.
run wwctl container exec "$IMAGE" /bin/bash -c '
  KVER=$(rpm -q kernel --qf "%{VERSION}-%{RELEASE}.%{ARCH}\n" | sort -V | tail -1)
  make -j -C /opt/beegfs/src/client/client_module_7/build KDIR=/usr/src/kernels/$KVER || exit 1
  install -D /opt/beegfs/src/client/client_module_7/build/beegfs.ko \
    /lib/modules/$KVER/extra/beegfs.ko
  depmod -a $KVER
  sed -i "s/^buildEnabled.*/buildEnabled=false/" /etc/beegfs/beegfs-client-autobuild.conf || true'

# 9. Services
run wwctl container exec "$IMAGE" /bin/bash -c 'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client home.mount scratch.mount opt-ohpc-pub.mount; systemctl disable firewalld 2>/dev/null || true'

# 10. Users (from head /etc/passwd — created by ansible) then final build
run wwctl container syncuser --write "$IMAGE"
run wwctl container build "$IMAGE"
echo "image '$IMAGE' built. nodes pick it up on next PXE boot." >&2
