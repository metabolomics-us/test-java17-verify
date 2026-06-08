# Rocky 9 — head node kvm-node-12 (Warewulf/slurmctld/slurmdbd/beegfs-mgmtd)
# Serve from workstation:  python3 -m http.server 8000
# At installer boot prompt: inst.ks=http://<workstation-ip>:8000/provision/kickstart/head-kvm-node-12.ks
text
lang en_US.UTF-8
keyboard us
timezone America/Los_Angeles --utc
rootpw --lock
# FILL-IN (Task 15/16): root pubkey, gateway, nameserver
sshkey --username=root "FILL_ROOT_SSH_PUBKEY"
network --device=0c:c4:7a:6b:70:db --bootproto=static --ip=192.168.5.31 --netmask=255.255.255.0 --gateway=FILL_GATEWAY --nameserver=FILL_DNS --hostname=kvm-node-12 --onboot=yes
firewall --enabled --ssh
selinux --permissive
services --enabled=sshd,chronyd

# SAFETY GUARD — runs before any partitioning; halts the install (no disk wipe)
# unless this machine carries kvm-node-12's provisioning NIC MAC. Turns
# "wipes whatever box you booted" into "refuses to wipe the wrong box".
%pre --erroronfail --log=/tmp/ks-guard.log
EXPECT="0c:c4:7a:6b:70:db"   # kvm-node-12 eno2 (see inventory/macs.csv)
if ! grep -qix "$EXPECT" /sys/class/net/*/address; then
  echo "FATAL: NIC MAC $EXPECT not present — this kickstart is for kvm-node-12 ONLY."
  echo "Refusing to partition/wipe this machine. MACs present:"
  cat /sys/class/net/*/address
  exit 1
fi
echo "Guard OK: $EXPECT present — proceeding with kvm-node-12 install."
%end

# Disks: sda(74G RAID vol)=OS, sdb(697G RAID vol)=/var/lib/warewulf, nvme untouched (spare)
ignoredisk --only-use=sda,sdb
zerombr
clearpart --all --initlabel --drives=sda,sdb
part biosboot --fstype=biosboot --size=1 --ondisk=sda
part /boot --fstype=xfs --size=1024 --ondisk=sda
part swap --size=8192 --ondisk=sda
part / --fstype=xfs --grow --ondisk=sda
part /var/lib/warewulf --fstype=xfs --grow --ondisk=sdb

%packages
@^minimal-environment
chrony
%end

reboot
