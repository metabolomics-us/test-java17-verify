# Cluster-wide DHCP for `.5` addresses + `vim-enhanced` everywhere

**Date:** 2026-06-22
**Status:** Approved (design)
**Branch:** `feat/cluster-dhcp-addressing`

## Goal

Every cluster node obtains its `192.168.5.0/24` ("`.5` fabric") address via **DHCP**
instead of static config. The DHCP server (`192.168.5.1`, the fabric router — not
managed by this repo) is configured with **static reservations** so each node
deterministically receives the same IP it has today.

**The single exception:** the head node's **campus/public** address
(`128.120.143.172` on `ens1f0`) stays **static**. The head's *cluster* address
(`192.168.5.31` on `ens1f1`) does move to DHCP.

Additionally, every node must have the `vim-enhanced` package installed.

## Non-goals / constraints

- **IP map is unchanged.** Reservations on `.1` preserve the exact current map
  (`kvm-node-N → 192.168.5.(19+N)`, head `=.31`, storage `.29/.30`). Therefore
  `head_ip`, `/etc/hosts`, `beegfs_ids`, and inventory `ansible_host` values stay
  valid as-is — only the *assignment mechanism* flips from static to DHCP.
- **`.1` is owned by the user.** This repo touches node-side config only. The
  reservation map on the DHCP server is a **precondition** (see below), not a
  deliverable here.
- **Declarative only.** No live imperative `nmcli` (it caused a prior lockout).
  Head and storage network changes go through `nmstate`; compute through the
  Warewulf overlay.

## Precondition (user-owned, must exist BEFORE applying)

The `192.168.5.1` DHCP server must have static reservations pinning the identical
map for: the head 10G cluster NIC MAC (`ens1f1`), each storage `storage_10g_mac`
(node-10/11), and each compute node's PXE/cluster MAC (from `inventory/macs.csv`).
If a reservation is missing or wrong, that node will not receive its pinned IP and
dependent services (`head_ip`-bound daemons, BeeGFS, Slurm) will break.

## Current state (baseline)

| Tier | Nodes | How the `.5` IP is set today |
|------|-------|------------------------------|
| Head | kvm-node-12 | nmstate **static**: cluster `ens1f1`=`.31`, campus `ens1f0`=`128.120.143.172` (public). Install-time also in `head-kvm-node-12.ks`. |
| Storage | node-10, 11 | kickstart `network --bootproto=static --ip=…` (persists at runtime). The storage role does **not** touch networking. |
| Compute | 1,3,4,5,6,8,9 | Warewulf `wwctl node add --ipaddr` → wwinit overlay bakes a static NIC. Stateless (re-provisions on reboot). |

`vim-enhanced`: present on head + storage via the `common` role base packages;
**missing** from the compute image (`scripts/ww-build-image.sh`) — compute nodes are
not in the Ansible inventory, so they only get what the image bakes in.

## Design

### Component 1 — Head (nmstate, declarative)

Edit `ansible/roles/head/templates/head-nmstate.yml.j2`, cluster NIC
`{{ head_cluster_nic }}` (ens1f1):

```yaml
  - name: {{ head_cluster_nic }}
    type: ethernet
    state: up
    ipv4:
      enabled: true
      dhcp: true
      auto-dns: false       # campus (ens1f0) owns DNS — keep the dns-resolver block
      auto-gateway: false   # campus owns the default route
      auto-routes: false    # ignore any routes the .1 lease offers
    ipv6:
      enabled: false
```

Unchanged: the `dns-resolver` block, the campus `0.0.0.0/0` route, the campus NIC
(static public IP), and the disabled onboard NICs. `head_ip` in
`group_vars/all/main.yml` stays `192.168.5.31` (the reservation pins it; every
service still binds to it).

Mirror the identical cluster-NIC edit into:
- the committed reference `provision/nmstate/head-kvm-node-12.yml`, and
- the head kickstart `provision/kickstart/head-kvm-node-12.ks` (its install-time
  `network` line and its embedded nmstate block) — so a head reinstall stays
  coherent.

Applied by the existing `roles/head/tasks/network.yml` task (`nmstatectl apply`,
which carries built-in checkpoint/rollback on connectivity loss).

### Component 2 — Storage (new nmstate in the storage role + kickstart)

**Live nodes** (node-10/11 are already installed — a kickstart edit alone would
*not* flip them):

- Add `nmstate` package install + a rendered `storage-nmstate.yml.j2` to the
  `storage` role. The storage NIC name is derived from `storage_10g_mac` via
  Ansible facts (match the interface whose `macaddress` equals `storage_10g_mac`).
- Desired state: that NIC → `dhcp: true` with `auto-dns/auto-gateway/auto-routes:
  true` (storage *should* take `.1` as gateway + DNS — those equal
  `cluster_gateway`/`cluster_dns`). IPv6 disabled.
- Apply with `nmstatectl apply` (`changed_when: false`, same honesty note as head).
- Run the storage play **serially** (`serial: 1`) so a mistake cannot drop both
  storage nodes (and thus the BeeGFS tier) at once.

**Future installs:** `provision/kickstart/storage-node.ks.j2` line 13 →

```
network --device={{ storage_10g_mac }} --bootproto=dhcp --hostname={{ inventory_hostname }} --onboot=yes
```

Re-render `provision/kickstart/rendered/*.ks` via `ansible/render-kickstarts.yml`.

### Component 3 — Compute (Warewulf overlay + image)

- A repo-managed Warewulf network overlay renders **DHCP** (NetworkManager
  `method=auto` / `BOOTPROTO=dhcp`) for the node's primary netdev instead of the
  baked static IP, and is added to the default profile. The exact WW 4.7 overlay
  file/path is confirmed during planning (the default `wwinit` overlay's NM/ifcfg
  template, overridden in-repo). `auto-*` from the `.1` lease are accepted (gw+DNS
  = `.1`, correct for compute).
- `ww-register-nodes.sh` keeps registering MAC + netdev; the static
  `--ipaddr/--gateway/--netmask` become informational only (the overlay no longer
  consumes them at runtime). Kept to avoid disturbing WW bookkeeping.
- Add `vim-enhanced` to the `dnf --installroot` package list in
  `scripts/ww-build-image.sh` (step 2).
- Apply: `wwctl overlay build` + `ww-build-image.sh`; stateless nodes re-provision
  on reboot (canary node-9 first, then the rest).

### Component 4 — vim-enhanced on head + storage

Already installed by the `common` role (`vim-enhanced` in base packages). No change;
verified by the smoke check.

## Apply sequence & data flow

1. **Precondition (user):** `.1` reservations for the identical map exist.
2. `ansible-playbook ansible/site.yml`:
   - head cluster NIC → DHCP (campus = safety net),
   - storage NICs → DHCP (serial),
   - `common` ensures `vim-enhanced` (already present).
3. `ansible-playbook ansible/render-kickstarts.yml` → coherent future installs.
4. On the head: `wwctl overlay build` + `scripts/ww-build-image.sh`; canary-reboot
   node-9, verify, then reboot the remaining compute nodes.

## Error handling / risks

- **Head (highest risk).** Campus `ens1f0` keeps the static public IP + the default
  route, so campus SSH (`128.120.143.172`) survives a cluster-NIC misconfig — no
  full lockout. nmstate checkpoint auto-rolls-back on connectivity loss.
  **Verify post-reboot:** `.31` is DHCP-assigned on `ens1f1`; `ip route` shows the
  default route via campus **only** (the `.1` lease did not inject one); and
  `warewulfd`, `dnsmasq` (`listen-address={{ head_ip }}`), `beegfs-mgmtd`, and
  `grafana` (bound to `head_ip`) all still bind. If a DHCP-lease-vs-service race
  appears at boot, set the NM connection `ipv4.may-fail=no` (wait-for-lease) so
  `network-online.target` blocks on the lease.
- **Storage.** The single `.5` NIC is also the Ansible path. Mitigated by serial
  apply + nmstate checkpoint rollback + the pinned reservation (reacquires the same
  `.29/.30`). Verify Ansible still reaches both after.
- **Compute.** Stateless — a bad overlay is recovered by revert + reboot. Canary
  node-9 before the fleet.
- **Ordering.** Reservations must exist first (precondition). Flipping a node to
  DHCP with no reservation = no pinned IP.

## Testing

- **Render / unit.** Assert: head nmstate renders `dhcp:true` + `auto-* false` on
  the cluster NIC and static on campus; storage nmstate renders `dhcp:true`;
  kickstart renders `--bootproto=dhcp`; `ww-build-image.sh` includes `vim-enhanced`;
  the compute overlay renders DHCP. Extend existing `scripts/test-ww-*.sh` where
  they cover the touched scripts.
- **Idempotence.** Re-run `site.yml` → no changes (honest `changed_when`).
- **Live smoke.** Head on `.31` with default route via campus only; storage
  `.29/.30` via DHCP and Ansible-reachable; canary compute node boots, gets its
  `.5` via DHCP, `slurmd` IDLE, BeeGFS mounts, `vim` present on a compute node.

## Files touched

- `ansible/roles/head/templates/head-nmstate.yml.j2`
- `provision/nmstate/head-kvm-node-12.yml`
- `provision/kickstart/head-kvm-node-12.ks`
- `ansible/roles/storage/tasks/main.yml` (+ new `templates/storage-nmstate.yml.j2`)
- `ansible/site.yml` (storage play `serial: 1`)
- `provision/kickstart/storage-node.ks.j2` (+ re-rendered `rendered/*.ks`)
- `scripts/ww-build-image.sh` (add `vim-enhanced`)
- new repo-managed Warewulf compute network overlay (+ default-profile wiring)
- existing `scripts/test-ww-*.sh` extended as needed
