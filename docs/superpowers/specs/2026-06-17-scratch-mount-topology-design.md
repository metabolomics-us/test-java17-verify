# Scratch-mount topology fix — design

**Date:** 2026-06-17
**Branch:** `fix/scratch-mount-topology`
**Status:** approved (brainstorming) → ready for implementation plan

## Problem

Provisioned compute nodes (verified on node-9) PXE-boot and `slurmd` registers, but
Slurm holds them `DRAIN` / `INVALID_REG` ("Low TmpDisk") because the node-local
scratch disk never mounts — even though the partition is healthy
(`mount /dev/disk/by-partlabel/scratch` works by hand). This blocks every node from
entering service.

### Root cause

The node-local scratch lives at `/scratch/local`, **nested under** the BeeGFS bind
mount `/scratch`. Two failure modes both stem from that nesting:

1. **Dependency failure.** `/scratch` is a BeeGFS bind (`scratch.mount`,
   `Requires=beegfs-client.service`). When the storage tier is down,
   `beegfs-client.service` fails → `scratch.mount` fails → systemd's auto-generated
   `RequiresMountsFor=/scratch` on the nested `/scratch/local` mount fails it too.
   `journalctl`: *"Dependency failed for /scratch/local."*
2. **Ordering cycle.** A local-fs mount (`/scratch/local`) carrying
   `RequiresMountsFor=/scratch` drags a network-dependent BeeGFS mount into local-fs
   ordering: `scratch.mount → beegfs-client.service → network-online.target → … →
   local-fs.target`.

Contributing detail: the image's BeeGFS `.mount` units use a hard
`Requires=beegfs-client.service` (`scripts/ww-build-image.sh:105`), unlike the head,
which already uses the tolerant `bind,nofail,x-systemd.requires=` fstab pattern
(`ansible/roles/head/tasks/beegfs.yml:66`). The previously-suspected Warewulf NFS
overlap (`warewulf:/home`, `warewulf:/opt`) is **not** a current factor:
`warewulf.conf` already sets `nfs: enabled: false`.

## Solution

Give the two distinct concerns two distinct, non-overlapping paths, and make the
shared (BeeGFS) mounts tolerant of a down storage tier via `nofail` + automount.

| Concern | Path | Backing | Failure semantics |
|---|---|---|---|
| Node-local scratch (Slurm `TmpFS`) | `/localscratch` | local ext4 disk, Warewulf-provisioned | hard mount at boot (local-fs); its absence correctly DRAINs the node |
| Shared scratch | `/scratch` | BeeGFS bind | `nofail` + automount — mounts on first access; auto-appears when tier comes up, no reboot |
| Shared home | `/home` | BeeGFS bind | `nofail` + automount |
| Shared OpenHPC pub | `/opt/ohpc/pub` | BeeGFS bind | `nofail` + automount |

Moving node-local scratch out from under `/scratch` to the top-level sibling
`/localscratch` removes **both** failure modes at once: no `RequiresMountsFor=/scratch`
on the local mount (no dependency failure) and no local-fs mount pulling a
network-dependent mount into local-fs ordering (no cycle). The `nofail` + automount
binds are graceful-degradation insurance and zero-reboot recovery, not the primary fix.

node-9's second local disk follows the same rename: `/scratch/local2` → `/localscratch2`.

### Why automount

A `.automount` unit per path is available early and blocks nothing at boot; the
`Requires=beegfs-client.service` dependency lives on the triggered `.mount` unit, which
only fires on first access. This keeps the boot path free of any BeeGFS ordering
dependency **and** transparently mounts the shared trees the first time anything touches
them after the storage tier comes up — no reboot, no manual remount.

### Mechanism deviation from initial brainstorm (recorded 2026-06-17)

The brainstorm chose `/etc/fstab` lines mirroring the head. During planning this was
found unsafe on **compute** nodes: Warewulf's `wwinit` overlay renders `/etc/fstab` at
boot from the node's configured filesystems, **overwriting** any fstab lines baked into
the image rootfs. The head is exempt only because it is a stateful, non-Warewulf-managed
node whose fstab is owned by Ansible. Evidence the unit mechanism is correct on compute:
the original image used systemd `.mount` units (in `/etc/systemd/system/`, which overlays
do not touch) and those *did* activate on node-9 — the bug was the nesting + hard
`Requires=`, not the unit mechanism.

**Resolution:** the three BeeGFS binds use a systemd **`.automount` + `.mount` unit pair**
per path in `/etc/systemd/system/` (overlay-immune), enabling only the `.automount`. End
semantics are identical to the approved design (nofail-equivalent + automount). The core
of the design — decoupling node-local scratch to `/localscratch` — is unchanged.

## Concrete file changes

### `scripts/ww-register-nodes.sh` (Warewulf ignition disk layout)
- node-9 big disk: `--fspath /scratch/local` → `/localscratch`
- node-9 small disk: `--fspath /scratch/local2` → `/localscratch2`
- G7 branch: `--fspath /scratch/local` → `/localscratch`

### `scripts/ww-build-image.sh`
- Rework the bind-mount loop (lines 101–116) so each of the three binds writes a
  `.automount` + `.mount` unit pair into `/etc/systemd/system/`:
  - `<name>.mount`: `Requires=`+`After=beegfs-client.service`; `[Mount]` `What=/mnt/beegfs/<sub>`,
    `Where=<path>`, `Type=none`, `Options=bind`. **No `[Install]` section** (it is pulled
    in by its automount, never enabled directly).
  - `<name>.automount`: `[Automount] Where=<path>`; `[Install] WantedBy=multi-user.target`.
- Mountpoint `mkdir` (currently `mkdir -p /home /scratch /opt/ohpc/pub`): keep those
  three (automount targets must exist) and **add** `/localscratch` and `/localscratch2`
  so the local-disk mount targets exist in the image.
- Change the `systemctl enable` line (131): replace `home.mount scratch.mount
  opt-ohpc-pub.mount` with the **automount** units `home.automount scratch.automount
  opt-ohpc-pub.automount`. Keep `beegfs-client`, `beegfs-helperd`, `munge`, `slurmd`,
  `chronyd` enabled.

### `ansible/roles/head/templates/slurm.conf.j2`
- `TmpFS=/scratch/local` → `TmpFS=/localscratch`. `TmpDisk` values unchanged
  (`900000` G7 / `1800000` node-9); slurmd's `statvfs` of the local disk still satisfies
  them.

### `ansible/roles/head/templates/job_container.conf.j2`
- `BasePath=/scratch/local` → `BasePath=/localscratch`.

### Out of scope (no change)
- The **head's** BeeGFS binds stay on the plain `nofail` pattern (always-on stateful
  node, brought up after storage, already working). Could be aligned to one identical
  pattern later if desired.
- The head keeps its own `/scratch` BeeGFS bind; it has no local scratch disk.
- NFS overlap needs no change — `nfs: enabled: false` already prevents it.

## Error handling / degradation

- **BeeGFS tier down at boot:** node boots, `/localscratch` mounts, `slurmd` registers,
  node is schedulable for local jobs. `/scratch`, `/home`, `/opt/ohpc/pub` are present as
  automount points but not yet mounted — absent, not failed.
- **BeeGFS tier comes up later:** first access (login touching `/home`, lmod reading
  `/opt/ohpc/pub`, a job writing `/scratch`) transparently triggers the mount. No reboot,
  no manual remount.
- **Local scratch disk missing/unformatted:** the local-fs mount fails → slurmd reports
  tiny TmpDisk → node DRAINs. This is the correct signal for a real local-disk problem,
  no longer conflated with storage-tier state.

## Testing / verification

### Dry-run (no hardware)
- `DRY_RUN=1 ./scripts/ww-build-image.sh` shows the three fstab lines (not `.mount`
  units) and the `/localscratch` + `/localscratch2` mkdir. Update
  `scripts/test-ww-build-image.sh` to assert the new shape.
- `DRY_RUN=1 ./scripts/ww-register-nodes.sh` shows `--fspath /localscratch` (and
  `/localscratch2`). Update `scripts/test-ww-register-nodes.sh`.

### Live on node-9 (already provisioned)
Rebuild the image + overlay, re-register node-9's disk layout, reboot. Then confirm:
1. `/localscratch` mounted (~1.8T ext4), independent of BeeGFS.
2. `journalctl -b` shows no ordering cycle and no failed mount units.
3. `scontrol update nodename=kvm-node-9 state=resume` clears DRAIN and the node stays UP
   (TmpDisk satisfied).
4. With the BeeGFS tier brought up while node-9 is running, `ls /scratch` (or `/home`)
   triggers the mount on demand — confirm it mounts with no reboot.

### Implementation caveat to confirm in the plan
node-9's big disk is registered with `--diskwipe`. Re-registering must not reformat the
persistent scratch partition; confirm the wipe directive does not fire against the
already-labeled partition (node-9 scratch is empty anyway, so low risk).
