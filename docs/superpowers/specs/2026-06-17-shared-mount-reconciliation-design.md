# BeeGFS shared-mount reconciliation — design

**Date:** 2026-06-17
**Status:** approved (brainstorming) → ready for implementation plan
**Follows:** `2026-06-17-scratch-mount-topology-design.md` (node-local scratch already
decoupled to `/localscratch` and merged; node-9 verified IDLE/in-service).

## Problem

Live verification of the scratch-mount fix on node-9 revealed a systemd **ordering
cycle** on the BeeGFS *shared* mounts (`/home`, `/scratch`, `/opt/ohpc/pub`), with two
distinct causes:

1. **Local-fs ordering.** The image's hand-written BeeGFS bind `.mount` units are
   `Type=none` (bind), so systemd treats them as *local* filesystems and orders them
   `Before=local-fs.target`. But they `Requires=beegfs-client.service`, which starts
   *after* the network (post-`local-fs.target`). → cycle; systemd deletes the `.mount`
   start jobs to break it.
2. **NFS overlap.** Warewulf's `default` profile carries a stock `fstab` **resource**
   that injects NFS mounts into every node's `/etc/fstab`:
   `warewulf:/home → /home` and `warewulf:/opt → /opt` (rendered by the `fstab`
   overlay, `/usr/share/warewulf/overlays/fstab/rootfs/etc/fstab.ww`). `systemd-fstab-generator`
   turns `warewulf:/opt` into a network-ordered `opt.mount`; our `/opt/ohpc/pub`
   automount nests under `/opt` (`RequiresMountsFor=/opt`) → pulls in that
   network-ordered `opt.mount` → second cycle, deleting `opt-ohpc-pub.automount`.

These NFS mounts also **conflict** with the cluster's BeeGFS design (`beegfs.yml` binds
`/home`, `/scratch`, `/opt/ohpc/pub` from BeeGFS), and they don't even work: the head
runs **no NFS server** (`nfs-server` inactive; `warewulf.conf` `nfs: enabled: false`).
Result today: compute nodes have no working `/home` by either path.

The `nfs: enabled: false` in `warewulf.conf` does **not** prevent these — the entries
come from the `default` profile's `resources.fstab` in `/etc/warewulf/nodes.conf`, a
stock OpenHPC/Warewulf default, not from the NFS-server config.

## Decision

`/home`, `/scratch`, `/opt/ohpc/pub` are all provided by **BeeGFS** (matching
`beegfs.yml`). The Warewulf NFS fstab resources are removed. The BeeGFS binds are
expressed as Warewulf `default`-profile **fstab resources** (not hand-written image
units), so the `fstab` overlay renders them and `systemd-fstab-generator` produces
correct `_netdev` + automount units — the same proven mechanism the head uses, instead
of bespoke units (which is where the cycle bug originated).

## Solution

Replace the two NFS `resources.fstab` entries on the `default` profile with three
BeeGFS bind entries:

| spec | file | vfstype | mntops |
|---|---|---|---|
| `/mnt/beegfs/home` | `/home` | `none` | `bind,nofail,_netdev,x-systemd.automount,x-systemd.requires=beegfs-client.service` |
| `/mnt/beegfs/scratch` | `/scratch` | `none` | `bind,nofail,_netdev,x-systemd.automount,x-systemd.requires=beegfs-client.service` |
| `/mnt/beegfs/opt-ohpc-pub` | `/opt/ohpc/pub` | `none` | `bind,nofail,_netdev,x-systemd.automount,x-systemd.requires=beegfs-client.service` |

Why this fixes both cycles:
- `_netdev` reclassifies the binds as remote-fs → `systemd-fstab-generator` orders them
  after `remote-fs-pre.target`/network, **not** `Before=local-fs.target`. Cycle #1 gone.
- Removing `warewulf:/opt` means no `opt.mount`; `/opt` is local (on root) again, so the
  `/opt/ohpc/pub` automount's `RequiresMountsFor=/opt` no longer pulls a network-ordered
  unit. Cycle #2 gone.
- `x-systemd.automount` keeps boot non-blocking and mounts each tree on first access once
  the tier is up — no reboot. `nofail` is belt-and-suspenders.

The node-local `/localscratch` / `/localscratch2` mounts are unchanged — already
resource-driven via the profile's `FileSystems` (ignition disk layout), rendered with
`noauto` and mounted by their own systemd units.

## Concrete changes

### `scripts/ww-build-image.sh`
- **Remove** the hand-written `.automount`+`.mount` unit-pair loop (added in the prior
  task) and drop the three `*.automount` units from the `systemctl enable` line.
- **Keep** `mkdir -p /home /scratch /opt/ohpc/pub /localscratch /localscratch2` (automount
  targets must exist in the image) and the `beegfs-client beegfs-helperd munge slurmd
  chronyd` enablement. The image no longer defines the shared binds.

### New: `scripts/ww-set-shared-mounts.sh`
- Idempotent, runs on the head. Sets the `default` profile's `resources.fstab` to the
  three BeeGFS bind entries above (replacing any NFS entries), then `wwctl overlay build`.
- Mechanism: rewrite `/etc/warewulf/nodes.conf` (`nodeprofiles.default.resources.fstab`)
  with `python3` + PyYAML (confirmed present on head: PyYAML 5.4.1) — load the YAML, set
  the `default` profile's `resources.fstab` to the three bind entries, dump back. `wwctl`
  reads the file fresh on the next `overlay build`. (Direct YAML rewrite is acceptable:
  `nodes.conf` is machine-managed by `wwctl`, so key reordering is harmless.)
- Supports `DRY_RUN=1` (print intended resource, don't write), matching the other scripts.

### Tests
- `scripts/test-ww-build-image.sh`: invert the bind-unit assertions — assert the
  `.automount`/`.mount` WRITE markers are **absent** and the enable line no longer lists
  `*.automount`; keep the `/localscratch` mkdir assertion.
- New `scripts/test-ww-set-shared-mounts.sh`: DRY_RUN asserts the three
  `bind,nofail,_netdev,x-systemd.automount,…beegfs-client.service` bind entries are set
  for `/home`, `/scratch`, `/opt/ohpc/pub`, and that no `vfstype: nfs` / `warewulf:` entry
  remains.

## Error handling / degradation
- **BeeGFS tier down:** `/home`, `/scratch`, `/opt/ohpc/pub` are armed automount points
  (not mounted); node boots, `slurmd` registers, `/localscratch` mounts → node is
  schedulable for local jobs. No `/home` until the tier is up (accepted). First access
  after the tier returns mounts each tree — no reboot.
- **No NFS mounts** → no `opt.mount`, no `/opt` nesting cycle; `journalctl -b` cycle-free.
- **node-local scratch** unchanged and independent of BeeGFS.

## Testing / verification
- **Offline:** `./scripts/test-ww-build-image.sh` and `./scripts/test-ww-set-shared-mounts.sh`
  → `ALL PASS`.
- **Live on node-9** (reuse `scripts/reprovision-node.sh`): rebuild image, run
  `ww-set-shared-mounts.sh`, reprovision node-9. Confirm:
  1. `reprovision-node.sh`'s ordering-cycle gate now **passes** (`journalctl -b` shows no
     ordering cycle, no deleted jobs).
  2. `/home`, `/scratch`, `/opt/ohpc/pub` are armed automounts; `/localscratch` mounts;
     node stays `IDLE`.
  3. With the BeeGFS tier up, `ls /scratch` (or `/home`) triggers the mount with no reboot.

## Rollout note
Only node-9 has been reprovisioned for the scratch fix. Applying this change requires the
same per-node reprovision (`./scripts/reprovision-node.sh kvm-node-<N>`) when each node is
brought into service.
