# Rocky 9 — BeeGFS storage nodes kvm-node-10 (.29) / kvm-node-11 (.30)
# Copy per node and FILL-IN: ip, 10G NIC MAC (from preflight), gateway, dns, hostname, pubkey.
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
