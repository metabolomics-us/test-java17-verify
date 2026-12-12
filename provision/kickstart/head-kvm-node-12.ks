# Rocky 9 — head node kvm-node-12 (Warewulf/slurmctld/slurmdbd/beegfs-mgmtd)
# Serve from workstation (on br5, dynamic — confirm IP with `ip -o -4 addr show br5`): python3 -m http.server 8000
# At installer boot prompt: inst.ks=http://<workstation-br5-ip>:8000/provision/kickstart/head-kvm-node-12.ks
text
lang en_US.UTF-8
keyboard us
timezone America/Los_Angeles --utc
rootpw --lock
# Local admin account for console/recovery + sudo (root stays key-only SSH).
# NO PASSWORD IS STORED HERE, and the previous arrangement must not come back.
# The old line carried a crypt(3) SHA-512 hash and a comment reasoning that this
# was safe because the plaintext was not committed. That is backwards: the hash is
# the artifact an offline attack needs, glibc SHA-512-crypt at 5000 rounds falls to
# a dictionary run on commodity hardware, and this file's audience is wider than
# any password deserves — it is fetched unauthenticated across the cluster fabric
# while a head node installs, and read by everyone who can read the repo plus every
# clone, fork and CI cache of it. See metabolomics-us/fiehnlab-slurm-cluster#269;
# scripts/test-kickstart-credentials.sh fails the build if a hash reappears.
# admin is therefore key-only, authorised by the same cluster key root uses.
user --name=admin --groups=wheel --gecos="Cluster Admin"
# Filled 2026-06-09: dedicated cluster key (priv on workstation); gateway+DNS = .1 router
sshkey --username=root "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOmSiTTnqe3Dpnzr/BJBtFZ9CvLZymmwXVbJge06pXEG fiehnlab-cluster-root 20260608"
sshkey --username=admin "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOmSiTTnqe3Dpnzr/BJBtFZ9CvLZymmwXVbJge06pXEG fiehnlab-cluster-root 20260608"
network --device=0c:c4:7a:6b:70:db --bootproto=dhcp --hostname=kvm-node-12 --onboot=yes

# Install source over the network (works from a boot/minimal ISO too; reaches the
# internet via the .1 router). If booting the FULL DVD instead, these are harmless.
url --url="https://dl.rockylinux.org/pub/rocky/9/BaseOS/x86_64/os/"
repo --name="AppStream" --baseurl="https://dl.rockylinux.org/pub/rocky/9/AppStream/x86_64/os/"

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
# UEFI install (2026-06-09): firmware is in UEFI mode (F11 menu shows a UEFI EFI
# Shell), so a Legacy/MBR install gave a blank blinking cursor. Use an EFI System
# Partition; anaconda installs grub2-efi to it and adds the UEFI NVRAM boot entry.
bootloader --boot-drive=sda
part /boot/efi --fstype=efi --size=600 --ondisk=sda
part /boot --fstype=xfs --size=1024 --ondisk=sda
part swap --size=8192 --ondisk=sda
part / --fstype=xfs --grow --ondisk=sda
part /var/lib/warewulf --fstype=xfs --grow --ondisk=sdb

%packages
@^minimal-environment
chrony
nmstate
%end

# First-boot network: the head's real layout is the 10G card (ens1f0=campus,
# ens1f1=cluster), not the 1G eno2 used during install. Apply it once on first
# boot via nmstate (NM isn't running in %post, so we can't apply here directly).
# Mirrors provision/nmstate/head-kvm-node-12.yml and the Ansible head role.
%post
mkdir -p /etc/nmstate
cat > /etc/nmstate/head.yml <<'NMEOF'
dns-resolver:
  config:
    search:
      - server.fiehnlab.ucdavis.edu
    server:
      - 128.120.136.129
      - 128.120.136.133
      - 128.120.136.134
routes:
  config:
    - destination: 0.0.0.0/0
      next-hop-address: 128.120.143.1
      next-hop-interface: ens1f0
interfaces:
  - name: ens1f0
    type: ethernet
    state: up
    ipv4: {enabled: true, dhcp: false, address: [{ip: 128.120.143.172, prefix-length: 24}]}
    ipv6: {enabled: false}
  - name: ens1f1
    type: ethernet
    state: up
    ipv4: {enabled: true, dhcp: true, auto-dns: false, auto-gateway: false, auto-routes: false}
    ipv6: {enabled: false}
  - name: eno2
    type: ethernet
    state: down
  - name: eno1
    type: ethernet
    state: down
NMEOF
cat > /etc/systemd/system/head-netstate.service <<'SVCEOF'
[Unit]
Description=Apply head nmstate network on first boot
After=NetworkManager.service
Wants=NetworkManager.service
ConditionPathExists=/etc/nmstate/head.yml
[Service]
Type=oneshot
ExecStart=/usr/bin/nmstatectl apply /etc/nmstate/head.yml
# Only remove the state file once apply succeeded (ExecStartPost is skipped if
# ExecStart fails), so a failed first-boot apply is retried on the next boot.
ExecStartPost=/bin/rm -f /etc/nmstate/head.yml
StandardOutput=journal
StandardError=journal
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
SVCEOF
systemctl enable head-netstate.service

# --- SSH hardening on FIRST boot (before Ansible) — the campus NIC is internet-reachable ---
# Mirrors the common role: key-only from outside; password for non-root on the .5 fabric; root
# key-only everywhere. No network needed, so this protection is guaranteed at first boot.
cat > /etc/ssh/sshd_config.d/99-hardening.conf <<'SSHEOF'
# Default (incl. the campus/public NIC): key-only for everyone.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
MaxAuthTries 4
# From the .5 cluster fabric: allow password auth for non-root; root stays key-only.
Match Address 192.168.5.0/24
    PasswordAuthentication yes
    PermitRootLogin prohibit-password
SSHEOF
# Lab sources (ansible group_vars ssh_trusted_sources) are exempt from sshd's per-source penalties, but
# only on OpenSSH >= 9.8, where PerSourcePenaltyExemptList exists: Rocky 9's stock 8.7p1 treats it as a
# fatal 'Bad configuration option' and sshd would not start on first boot. Same gate as the common role.
# Inserted before the Match block, since a global keyword after it would apply only inside the Match.
sshd_ver=$(rpm -q --qf '%{VERSION}' openssh-server 2>/dev/null | sed 's/p.*//')
if [ -n "$sshd_ver" ] && [ "$(printf '%s\n' 9.8 "$sshd_ver" | sort -V | head -1)" = 9.8 ]; then
  sed -i '/^# From the .5 cluster fabric/i # Lab sources (group_vars ssh_trusted_sources) are exempt from sshd'"'"'s per-source penalties\nPerSourcePenaltyExemptList 192.168.5.0/24,128.120.136.17/32,128.120.143.36/32' \
    /etc/ssh/sshd_config.d/99-hardening.conf
fi
chmod 600 /etc/ssh/sshd_config.d/99-hardening.conf

# admin has no password by design (see the header note). Lock it explicitly rather
# than relying on anaconda's default, so the Match-block "PasswordAuthentication
# yes" from the .5 fabric can never be satisfied by an empty or default hash. Path
# in is the cluster key: `ssh admin@kvm-node-12`. If a serial/iKVM console login is
# ever needed for recovery, set one deliberately at that moment:
#   sudo passwd admin
usermod -L admin

# --- fail2ban (best-effort; a transient repo blip falls through to the Ansible converge) ---
if dnf -y install epel-release && dnf -y install fail2ban; then
  cat > /etc/fail2ban/jail.d/sshd.local <<'F2BEOF'
[sshd]
enabled  = true
backend  = systemd
# Never ban the lab's own sources (ansible group_vars ssh_trusted_sources).
ignoreip = 127.0.0.1/8 ::1 192.168.5.0/24 128.120.136.17/32 128.120.143.36/32
maxretry = 4
findtime = 10m
bantime  = 1h
F2BEOF
  systemctl enable fail2ban
else
  echo "WARN: fail2ban not installed in %post; Ansible converge will install it" >&2
fi
%end

reboot
