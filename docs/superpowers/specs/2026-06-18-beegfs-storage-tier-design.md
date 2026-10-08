# Design: BeeGFS storage tier buildout (kickstart-first, staged)

**Date:** 2026-06-18
**Status:** Approved (brainstorming) — ready for implementation plan.
**Related:** original cluster design `docs/superpowers/specs/2026-06-03-slurm-cluster-design.md` (§5.3 BeeGFS),
original plan `docs/superpowers/plans/2026-06-04-slurm-cluster-implementation.md` (Task 4 kickstarts, storage role, Task 18 ready-flag).

## Problem

The cluster's shared filesystem does not exist. A smoke test (2026-06-18) showed all 7 compute
nodes `IDLE` but **unable to run jobs**: `beegfs-client` fails fleet-wide with "Unable to proceed
without a working root metadata node," because the two storage nodes (`kvm-node-10`,
`kvm-node-11`) were **never built** — node-11 is powered off, node-10 has no usable/accessible OS.
`beegfs-mgmtd` runs on the head, but there is no meta/storage tier behind it, so `/home`,
`/scratch`, `/opt/ohpc/pub` never mount and slurmstepd stalls (~47s) → `srun` times out.

## Current state (what exists vs. what's missing)

**Exists in the repo / cluster:**
- `beegfs-mgmtd` active on the head (`192.168.5.31`), connauth = ansible-vault `vault_beegfs_conn_auth`.
- `ansible/roles/storage/tasks/beegfs.yml` — full meta+storage+client role (nvme partition, setup, register).
- `ansible/roles/head/tasks/beegfs.yml` — mgmtd + head client mount + binds, gated on `beegfs_storage_ready`.
- `provision/kickstart/storage-node.ks` — Rocky 9 fill-in template (OS on `sda`, `nvme0n1` untouched, `%pre` MAC guard).
- `group_vars`: `beegfs_ids` (node-10=1, node-11=2 → storage targets 101/201), `beegfs_storage_ready: false`,
  `beegfs_repo_url` (7.4.6 rhel9), `cluster_gateway=192.168.5.1`, `cluster_dns=[192.168.5.1]`, `head_ip=192.168.5.31`.
- Inventory `[storage]` = kvm-node-10 (.29), kvm-node-11 (.30). 10G NICs: node-10 `eno4` `0c:c4:7a:78:a4:b7`,
  node-11 `eno4` `0c:c4:7a:7c:35:5d`.

**Missing / broken (this buildout addresses):**
1. **Repo egress** from the cluster subnet is failing (head play aborts at `common` "Base packages":
   "Failed to download metadata for repo 'beegfs'"). Resolver is the `.1` router; it must resolve/route to
   Rocky + beegfs.io + OpenHPC. Both the OS install and the BeeGFS packages depend on this.
2. **Storage-node OS** — never installed (kickstart never run).
3. **BeeGFS server tier** — meta/storage never set up/registered.
4. **Buddy mirroring** — the design (§5.3) requires meta+storage buddy-mirror pairs, but the current
   `storage` role does **not** implement it (gap to fill).
5. **`beegfs_storage_ready`** is `false` — head + compute client mounts are gated off.

## Decisions (from brainstorming)

- **Templatize the kickstart** in the repo (Jinja, rendered per-node from inventory/group_vars) — not manual copy-and-fill.
- **Build in buddy mirroring** (meta + storage across node-10/11) as part of this buildout.
- **Fix repo egress first** as an explicit prerequisite stage.

## Design — five stages

### Stage 0 — Repo egress (prerequisite)
Diagnose why the cluster subnet can't reach Rocky/beegfs.io/OpenHPC repos (DNS via `.1` vs routing vs proxy).
Fix at the source (router DNS/route) or stand up a local mirror/proxy reachable from `192.168.5.0/24`.
**Exit criteria:** from the head (and, once installed, a storage node) `dnf makecache` succeeds for the
base + BeeGFS + OpenHPC repos. Until this passes, Stages 1–2 cannot complete.

### Stage 1 — Storage-node OS (kickstart)
Convert `provision/kickstart/storage-node.ks` into a Jinja template `storage-node.ks.j2` rendered per node
(values: 10G MAC + guard MAC, IP `.29`/`.30`, gateway/DNS from group_vars, hostname, the operator's root pubkey).
Keep the `%pre` MAC guard (refuse to wipe the wrong box). Disk: OS on `sda`, `nvme0n1` untouched.
**Confirm BIOS vs UEFI** at preflight — template the boot partition accordingly (`biosboot` vs an `efi` part).
Serve the rendered kickstarts over HTTP from the workstation; power on node-11; boot the Rocky 9 installer
on each node via BMC virtual media (`inst.ks=http://<workstation>:8000/...`).
**Exit criteria:** both nodes installed, reboot, and accept root SSH with the operator's key from the head.

### Stage 2 — BeeGFS server tier (Ansible)
`ansible-playbook site.yml --limit storage` runs `common` + `storage`: partitions `nvme0n1`
(p1 100GiB ext4 → `/data/beegfs/meta`; p2 rest xfs → `/data/beegfs/storage`), writes connauth,
runs `beegfs-setup-meta` / `beegfs-setup-storage` (IDs 1/2, storage targets 101/201, mgmtd = head),
points services at connauth, starts `beegfs-meta` + `beegfs-storage`.
**Exit criteria:** `beegfs-ctl --listnodes --nodetype=meta` and `--nodetype=storage` show both nodes
registered; `beegfs-ctl --listtargets --nodetype=storage` shows targets 101 + 201 online.

### Stage 3 — Buddy mirroring (net-new in the `storage` role)
After both nodes' meta + storage are registered, define buddy-mirror groups across node-10/11:
`beegfs-ctl --addmirrorgroup --automatic --nodetype=meta` and `--nodetype=storage` (run once, from the
head or a storage node; idempotent-guarded so reruns don't error). Enable metadata mirroring on the root
inode as required by BeeGFS for new filesystems.
**Exit criteria:** `beegfs-ctl --listmirrorgroups --nodetype=meta` and `--nodetype=storage` each show one
group pairing node-10 and node-11; mirroring is active.

### Stage 4 — Enable clients + verify
Flip `beegfs_storage_ready: true` (group_vars). Re-run the head play (head client mount + `/home`,
`/scratch`, `/opt/ohpc/pub` binds) and ensure compute nodes mount `/mnt/beegfs` (rebuild Warewulf overlay
if needed; the client is already enabled in the image).
**Exit criteria (the real goal):** `/mnt/beegfs` mounts on head + all compute nodes; `/home`, `/scratch`,
`/opt/ohpc/pub` are readable/writable cluster-wide; **the cluster smoke test passes** —
`srun -N7 hostname`, `/localscratch` + BeeGFS `/home`/`/scratch` writes, and a small MPI job all succeed.

## Verification

No unit-test harness for infra; verification is per-stage exit criteria (offline `bash -n`/`ksvalidator`
on the kickstart template + grep gates for role edits) plus the live exit-criteria checks above, ending
with the cluster smoke test from the prior session.

## Scope / non-goals

- Builds the storage tier and enables shared storage; does not change PXE/proxyDHCP, the compute image,
  or `/localscratch` (all working).
- The egress fix (Stage 0) is scoped to "make the needed repos reachable from the cluster subnet" — not a
  broader network redesign.
- Moving `slurmdbd`/control-plane HA to a storage node remains future work (design §5.3 note).

## Risks

- **Egress (Stage 0)** is the critical-path unknown; if the `.1` router can't be fixed, a local mirror adds
  scope. Everything downstream depends on it.
- **BIOS vs UEFI** on the R308.v6 must be confirmed before the kickstart wipes `sda` (the `%pre` MAC guard
  protects against wrong-machine, not wrong-firmware-mode).
- **Buddy mirroring** must be set up only after both nodes' targets are registered, and metadata mirroring
  generally must be enabled before data is written — so Stage 3 precedes heavy Stage 4 use.
- Powering on node-11 and installing both nodes is destructive to whatever is currently on their `sda`
  (intended — they were never configured). `nvme0n1` is partitioned fresh by the role.
