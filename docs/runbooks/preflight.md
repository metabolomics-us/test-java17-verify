# Preflight Runbook — physical layer before any wipe (spec §7/§10)

Record every captured value **in this file and in `ansible/group_vars/all/main.yml`**, then commit.

## A. Capture from the running (pre-wipe) machines — do FIRST
- [ ] `ip route show default` on any 192.168.5.x node → `cluster_gateway = ______`
- [ ] `cat /etc/resolv.conf` on the same node → `cluster_dns = ______`
- [ ] Campus uplink plan for kvm-node-12 eno1 (IP/prefix/gw on 128.120.143.0/24,
      from lab IT): `head_public_ip = ______`, `head_public_gateway = ______`
- [ ] Back up anything still wanted from the old swarm nodes (spec says clean slate — confirm).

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
      (proposed row) and re-run `scripts/test-ww-register-nodes.sh`. Confirmed MAC = ______

## D. All compute nodes (1,3,4,5,6,8,9)
- [ ] Set BIOS boot order: **PXE (on the provisioning NIC) first**, disk second.
      G7s: RBSU (F9) → Standard Boot Order. Old Ubuntu on local disk becomes unreachable dead weight.

## E. Head node (kvm-node-12)
- [ ] Cable eno1 (`0c:c4:7a:6b:70:da`) to the campus/public VLAN.
- [ ] Confirm BIOS vs UEFI (Setup screen). If UEFI: swap `biosboot` line in kickstarts
      for `part /boot/efi --fstype=efi --size=600`.

## F. kvm-node-7
- [ ] Diagnose via iLO / physical check. Not a blocker — rejoins later via
      `docs/runbooks/operations.md` § "Add a compute node".
