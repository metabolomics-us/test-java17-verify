# Rocky 9 — BeeGFS storage nodes kvm-node-10 (.29) / kvm-node-11 (.30)
# Copy per node and FILL-IN: ip, 10G NIC MAC, GUARD MAC (= the 10G MAC),
# gateway, dns, hostname, pubkey.  (node-10 eno4 0c:c4:7a:78:a4:b7;
# node-11 eno4 0c:c4:7a:7c:35:5d — see inventory/macs.csv)
# NIC is addressed by MAC so renamed interfaces can't bite:
text
lang en_US.UTF-8
keyboard us
timezone America/Los_Angeles --utc
rootpw --lock
sshkey --username=root "FILL_ROOT_SSH_PUBKEY"
network --device=FILL_10G_MAC --bootproto=static --ip=FILL_IP --netmask=255.255.255.0 --gateway=FILL_GATEWAY --nameserver=FILL_DNS --hostname=FILL_HOSTNAME --onboot=yes
firewall --enabled --ssh
selinux --permissive
services --enabled=sshd,chronyd

# SAFETY GUARD — runs before any partitioning; halts the install (no disk wipe)
# unless this machine carries the intended storage node's 10G NIC MAC.
# FILL_GUARD_MAC = the same MAC as FILL_10G_MAC above (per-node).
%pre --erroronfail --log=/tmp/ks-guard.log
EXPECT="FILL_GUARD_MAC"
if ! grep -qix "$EXPECT" /sys/class/net/*/address; then
  echo "FATAL: NIC MAC $EXPECT not present — wrong machine for this storage kickstart."
  echo "Refusing to partition/wipe this machine. MACs present:"
  cat /sys/class/net/*/address
  exit 1
fi
echo "Guard OK: $EXPECT present — proceeding with storage-node install."
%end

# Disks: sda(186G SSD)=OS; nvme0n1 untouched — BeeGFS meta+storage (partitioned by Ansible)
ignoredisk --only-use=sda
zerombr
clearpart --all --initlabel --drives=sda
part biosboot --fstype=biosboot --size=1 --ondisk=sda
part /boot --fstype=xfs --size=1024 --ondisk=sda
part swap --size=8192 --ondisk=sda
part / --fstype=xfs --grow --ondisk=sda

%packages
@^minimal-environment
chrony
%end

reboot
