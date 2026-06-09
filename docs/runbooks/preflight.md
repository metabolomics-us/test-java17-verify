# Preflight Runbook — physical layer before any wipe (spec §7/§10)

Record every captured value **in this file and in `ansible/group_vars/all/main.yml`**, then commit.

## A. Capture from the running (pre-wipe) machines — do FIRST
- [x] `cluster_gateway = 192.168.5.1` — captured 2026-06-08 from kvm-node-1/-3
      (`default via 192.168.5.1 dev ens2f0 proto dhcp`). Filled in group_vars.
- [x] `cluster_dns = [192.168.5.1]` — effective resolver on the fabric; verified it
      resolves repos.openhpc.community / www.beegfs.io / amazonaws.com. Filled in group_vars.
      (resolv.conf shows the 127.0.0.53 systemd-resolved stub; the real upstream is .1.)
- [x] Campus uplink for kvm-node-12 (2026-06-09): `ens1f0` (10G i40e) is live at
      `128.120.143.172/24`, gateway `128.120.143.1`, DNS `128.120.136.129/.133/.134`.
      (Original item said "eno1" — corrected; `eno1`/`eno2` are disabled. nmstate config
      at `provision/nmstate/head-kvm-node-12.yml`.)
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

## C. kvm-node-9 (fat compute) — ✅ DONE 2026-06-09
- [x] PXE enabled on ALL four I350 ports in BIOS (operator). Rescan confirmed all four
      `enp7s0f0..f3` up + cabled (carrier) + bonded; permanent MACs `00:25:90:4f:51:0c`
      / `:0d` / `:0e` / `:0f`. The registered provisioning MAC `enp7s0f0` =
      **`00:25:90:4f:51:0c`** (lowest port → expected BIOS first-PXE) is correct in
      `inventory/macs.csv`; no change needed.
- [ ] PXE-time safety net (Task 19): when node-9 first PXE-boots, watch
      `journalctl -u dnsmasq -f` on the head. If the DISCOVER MAC is `:0d/:0e/:0f`
      instead of `:0c`, add that MAC to node-9's Warewulf record (or re-register) —
      30-second fix, warewulfd matches the booting MAC.
- Note: node-9's 10G port (`enp2s0`, `00:1b:21:bf:02:7c`) is **not cabled** — it will
      run BeeGFS/MPI over the bonded 4×1G until its 10G is cabled (not a blocker).

## D. All compute nodes (1,3,4,5,6,8,9)
- [ ] Set BIOS boot order: **PXE (on the provisioning NIC) first**, disk second.
      G7s: RBSU (F9) → Standard Boot Order. Old Ubuntu on local disk becomes unreachable dead weight.

## E. Head node (kvm-node-12)
- [x] CORRECTION 2026-06-09: kvm-node-12 has a 2-port 10G i40e add-in card that the
      original inventory missed (only the onboard I350 ports were seen under the old
      Ubuntu). The real NIC roles are:
      - **`ens1f0` (10G)** = campus uplink: `128.120.143.172/24`, gateway
        `128.120.143.1`, campus DNS `128.120.136.129/.133/.134`. Carries the default
        route. Already cabled and live — no action needed.
      - **`ens1f1` (10G)** = cluster fabric: `192.168.5.31/24` (`head_ip`). No default
        route. Directly connected to the 10G cluster fabric. proxyDHCP runs here.
      - **`eno1` / `eno2` (1G onboard I350)** = **disabled**. The earlier "eno1 =
        campus uplink, eno2 = cluster" assumption is wrong.
      Head networking is managed declaratively with **nmstate** (Rocky-native; not
      nmcli, not netplan). Config: `provision/nmstate/head-kvm-node-12.yml`, rendered
      and applied by the Ansible head role.
- ~~[ ] Cable eno1 (`0c:c4:7a:6b:70:da`) to the campus/public VLAN.~~ — **DONE /
  SUPERSEDED 2026-06-09:** campus uplink is `ens1f0` (10G), already cabled and live
  at `128.120.143.172/24`. `eno1`/`eno2` are disabled.
- [x] CORRECTION 2026-06-09: kvm-node-12 firmware is **UEFI** (F11 boot menu shows a
      "UEFI: Built-in EFI Shell" entry). The earlier "legacy" guess from the old Ubuntu
      layout was wrong. A Legacy/MBR install gave a blank blinking cursor; head kickstart
      now uses an **EFI System Partition** (`part /boot/efi`). **Boot the install media
      via its `UEFI:` F11 entry** so anaconda performs a UEFI install. NOTE: storage
      nodes (R308) likely need the same — verify their F11 menu before installing them.
- [ ] Before serving the head kickstart: `ls -l /dev/disk/by-id/` on kvm-node-12 and
      confirm 74G MegaRAID vol = sda, 697G vol = sdb. If reversed, swap the
      `--ondisk`/`ignoredisk` targets in head-kvm-node-12.ks. Note: cluster name
      resolution (`ssh kvm-node-10` etc.) only works after the Ansible common role
      runs — use IPs immediately after first boot.

## F. kvm-node-7
- [ ] Diagnose via iLO / physical check. Not a blocker — rejoins later via
      `docs/runbooks/operations.md` § "Add a compute node".

## G. proxyDHCP / Warewulf verification (Task 17, at the head node)
- [ ] dnsmasq is the ONLY DHCP-ish responder on the head and is NOT a full DHCP server:
      `ss -ulnp | grep -E ':(67|69|4011)'` shows dnsmasq (proxyDHCP/TFTP), and there is
      no `dhcpd` process (`systemctl status dhcpd` → not-found is expected).
- [ ] `systemctl is-active dnsmasq` and `systemctl is-enabled dnsmasq` (reboot survival).
- [ ] `ls -l /var/lib/tftpboot/undionly.kpxe` exists (staged by the head role).
- [ ] Confirm the warewulfd iPXE URL for the installed version and fix the
      `dhcp-boot=tag:ipxe,...` line in `dnsmasq-proxy.conf.j2` if needed:
      `curl -sS http://192.168.5.31:9873/ipxe/<mac-hexhyp>` returns an iPXE script.
- [ ] PXE-boot ONE node; in `journalctl -u dnsmasq -f` confirm the proxyDHCP offer and
      that the node's ROM merges it with .1's address offer (it boots iPXE → fetches image).

## H. Blast-radius verification — PROVE targeting before any destructive step

Phase 1 touches hardware three ways; verify each is scoped before running it.

### H.1 DHCP coexistence — proxyDHCP (we do NOT control the subnet's DHCP)
- [x] **FINDING (2026-06-08): 192.168.5.1 is the subnet's DHCP server** AND its
      gateway + DNS. We cannot turn it off. But it already does exactly what we need
      for addressing: it **reserves each node's IP by MAC** (node-N → .19+N, verified
      on nodes 1/3/5/11) and sends gateway+DNS — it just sends **no PXE bootfile**.
- [x] **SOLUTION (implemented): proxyDHCP via dnsmasq on the head.** dnsmasq supplies
      PXE boot info ONLY and never assigns an address, so it cannot race/conflict with
      .1. .1 keeps handing out the reserved IPs; the head supplies the iPXE chain.
      Built into the head role (`dnsmasq-proxy.conf.j2`, `warewulf.yml`); Warewulf's
      own dhcpd/tftp are disabled (`warewulf.conf` dhcp/tftp `enabled: false`).
- [ ] Hardware-time verification (Task 17):
      - confirm the warewulfd iPXE URL for the installed Warewulf version and fix the
        `dhcp-boot=tag:ipxe,...` line in `dnsmasq-proxy.conf.j2` if it differs
        (`curl http://192.168.5.31:9873/ipxe/<mac-hexhyp>` should return an iPXE script);
      - PXE-boot ONE node and confirm its ROM merges the proxyDHCP boot offer with
        .1's address offer (watch `journalctl -u dnsmasq -f` for the PXE request);
      - `ls /var/lib/tftpboot/undionly.kpxe` exists; `systemctl is-enabled dnsmasq`.
      - Do NOT also run a second DHCP server on the head — proxyDHCP only.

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
- [ ] `wwctl node list` shows exactly the registered nodes — the safety layer is now
      warewulfd: a proxyDHCP boot offer goes to any PXE client, but **only registered
      MACs receive a node profile/image** (an unknown machine boots iPXE then gets nothing).
      Combined with the kickstart `%pre` guard, an unintended machine is never imaged or wiped.

### H.4 Ansible touches ONLY the 3 stateful nodes (before `ansible-playbook site.yml`)
- [ ] `cd ansible && ansible all --list-hosts` → exactly `kvm-node-10/11/12` (3 hosts).
- [ ] `ansible all -m ping` → 3 SUCCESS, no more. Inventory pins each by IP, so a
      name-resolution mistake can't redirect it. Use `--limit head` / `--limit storage`
      to stage the rollout one tier at a time.
