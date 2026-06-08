# Preflight Runbook — physical layer before any wipe (spec §7/§10)

Record every captured value **in this file and in `ansible/group_vars/all/main.yml`**, then commit.

## A. Capture from the running (pre-wipe) machines — do FIRST
- [x] `cluster_gateway = 192.168.5.1` — captured 2026-06-08 from kvm-node-1/-3
      (`default via 192.168.5.1 dev ens2f0 proto dhcp`). Filled in group_vars.
- [x] `cluster_dns = [192.168.5.1]` — effective resolver on the fabric; verified it
      resolves repos.openhpc.community / www.beegfs.io / amazonaws.com. Filled in group_vars.
      (resolv.conf shows the 127.0.0.53 systemd-resolved stub; the real upstream is .1.)
- [ ] Campus uplink plan for kvm-node-12 eno1 (IP/prefix/gw on 128.120.143.0/24,
      from lab IT): `head_public_ip = ______`, `head_public_gateway = ______`
- [ ] Back up anything still wanted from the old swarm nodes (spec says clean slate — confirm).
- [ ] In each kickstart, fill the `%pre` guard MAC: head uses `0c:c4:7a:6b:70:db`
      (already set); each storage copy sets `FILL_GUARD_MAC` = that node's 10G MAC
      (node-10 `0c:c4:7a:78:a4:b7`, node-11 `0c:c4:7a:7c:35:5d`). The guard halts
      the installer **before any disk wipe** if booted on the wrong machine.

## B. Storage nodes (kvm-node-10/11) — ✅ DONE 2026-06-04 (inventory re-collection)
- [x] X540 10G ports identified and cabled (verified 10000Mb/s links):
      node-10 10G NIC = eno4, MAC = 0c:c4:7a:78:a4:b7 (holds 192.168.5.29)
      node-11 10G NIC = eno4, MAC = 0c:c4:7a:7c:35:5d (holds 192.168.5.30)
      (R308 port map: eno1/2 = I210 1G, eno3/4 = X540 10G)
- [x] kvm-node-10's old 100Mb eno2 link: resolved by the move to eno4.
      NOTE: node-10's short-name DNS record died with the old eno2 lease —
      reach it by IP (192.168.5.29) until the cluster /etc/hosts scheme lands.

## C. kvm-node-9 (fat compute)
- [ ] Confirm BIOS PXE NIC: enter BIOS/iLO, check which NIC has PXE enabled; or PXE-boot it
      once with head dhcpd in known-MACs mode and watch `journalctl -u dhcpd -f` for the MAC.
      If it differs from `enp7s0f0` / `00:25:90:4f:51:0c`: correct `inventory/macs.csv`
      (proposed row) and re-run `scripts/test-ww-register-nodes.sh`.
      (Head node must be installed with dhcpd running — section E + Task 16 — before
      the PXE-probe method works; the BIOS-inspection method works any time.)
      Confirmed MAC = ______

## D. All compute nodes (1,3,4,5,6,8,9)
- [ ] Set BIOS boot order: **PXE (on the provisioning NIC) first**, disk second.
      G7s: RBSU (F9) → Standard Boot Order. Old Ubuntu on local disk becomes unreachable dead weight.

## E. Head node (kvm-node-12)
- [ ] Cable eno1 (`0c:c4:7a:6b:70:da`) to the campus/public VLAN.
- [x] BIOS (legacy) mode confirmed from live inventory (no EFI partition on any node's
      lsblk) — kickstart `biosboot` lines are correct as written. If a reinstalled BIOS
      gets switched to UEFI later: swap `biosboot` for `part /boot/efi --fstype=efi --size=600`.
- [ ] Before serving the head kickstart: `ls -l /dev/disk/by-id/` on kvm-node-12 and
      confirm 74G MegaRAID vol = sda, 697G vol = sdb. If reversed, swap the
      `--ondisk`/`ignoredisk` targets in head-kvm-node-12.ks. Note: cluster name
      resolution (`ssh kvm-node-10` etc.) only works after the Ansible common role
      runs — use IPs immediately after first boot.

## F. kvm-node-7
- [ ] Diagnose via iLO / physical check. Not a blocker — rejoins later via
      `docs/runbooks/operations.md` § "Add a compute node".

## G. Warewulf hardening verification (Task 17, at the head node)
- [ ] Replace the `lineinfile` deny-unknown-clients edit with a fully Ansible-managed
      template: `rpm -ql warewulf-ohpc | grep dhcpd.conf.ww`, copy it to
      `ansible/roles/head/templates/dhcpd.conf.ww.j2` with `deny unknown-clients;` inside
      the subnet block, and swap the warewulf.yml lineinfile task for an
      `ansible.builtin.template` task. (lineinfile is fine pre-hardware but brittle against
      `dnf reinstall warewulf-ohpc` / template format changes.)
- [ ] Confirm tftp unit name: `systemctl list-unit-files | grep tftp` (expect `tftp.socket`).
      If warewulfd serves TFTP itself (`ss -ulnp | grep :69` shows warewulfd), the
      `systemd name` field is a no-op — note which is true.
- [ ] Confirm `deny unknown-clients;` is in the RENDERED `/etc/dhcp/dhcpd.conf` (not just .ww):
      `grep deny /etc/dhcp/dhcpd.conf`
- [ ] Confirm dhcpd enabled for reboot survival: `systemctl is-enabled dhcpd`

## H. Blast-radius verification — PROVE targeting before any destructive step

Phase 1 touches hardware three ways; verify each is scoped before running it.

### H.1 Single DHCP authority on 192.168.5.0/24 (before starting Warewulf dhcpd)
- [!] **FINDING (2026-06-08): the 192.168.5.1 router IS currently a DHCP server**
      (live nodes hold `proto dhcp` leases with `dhcp-server-identifier 192.168.5.1`).
      It is also the fabric's gateway + DNS. **This must be reconciled before Warewulf's
      dhcpd goes live** — two DHCP servers answering the cluster MACs will race and break
      PXE (a node could get .1's plain lease instead of Warewulf's boot info).
      Resolution (coordinate with whoever controls .1 — "we own the subnet/DHCP" per spec):
      **disable DHCP on .1 and let Warewulf be sole DHCP authority**, while .1 stays as
      gateway + DNS (cluster_gateway / cluster_dns above). Do NOT also keep .1 serving DHCP.
- [ ] After reconciling, re-verify nothing but the head answers:
      `sudo nmap --script broadcast-dhcp-discover -e <iface>` or
      `sudo tcpdump -ni <iface> udp port 67` while a node PXE-boots — only the head replies.

### H.2 Kickstart wipes the RIGHT box (before booting any installer)
- [ ] The `%pre` guard is the machine-side net: it aborts the install (no `clearpart`)
      unless the expected provisioning-NIC MAC is present. Confirm each kickstart's
      `EXPECT=` MAC matches the machine you're about to boot (`grep EXPECT= <ks>`).
- [ ] Procedural double-check: you are physically booting the installer USB / iLO
      virtual media on the intended chassis (the guard catches mistakes, but verify anyway).
- [ ] `ignoredisk --only-use=` scopes which disks; confirm it lists only the OS disk(s)
      for that role (head: `sda,sdb`; storage: `sda`) — the data NVMe must NOT be listed.

### H.3 Warewulf provisions ONLY registered nodes (after head is up, before PXE-booting compute)
- [ ] Dry-run the registration and eyeball every IP/MAC/NIC before the real run:
      `DRY_RUN=1 GATEWAY=<gw> ./scripts/ww-register-nodes.sh`
- [ ] After the real run: `wwctl node list -a` shows exactly the 10 known nodes with
      correct IPs (`.20 .22 .23 .24 .25 .27 .28 .29 .30 .31`) and burned-in MACs.
- [ ] `grep -c '^host ' /etc/dhcp/dhcpd.conf` equals the number of registered nodes,
      and `grep deny /etc/dhcp/dhcpd.conf` shows `deny unknown-clients;` — so an
      unregistered machine PXE-booting on the subnet gets **no lease, no image**.

### H.4 Ansible touches ONLY the 3 stateful nodes (before `ansible-playbook site.yml`)
- [ ] `cd ansible && ansible all --list-hosts` → exactly `kvm-node-10/11/12` (3 hosts).
- [ ] `ansible all -m ping` → 3 SUCCESS, no more. Inventory pins each by IP, so a
      name-resolution mistake can't redirect it. Use `--limit head` / `--limit storage`
      to stage the rollout one tier at a time.
