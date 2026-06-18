# Design: deterministic G7 disk provisioning via Ignition filesystem-wipe

**Date:** 2026-06-18
**Status:** Approved (brainstorming) — ready for implementation plan.

## Problem

After the proxyDHCP gPXE→iPXE→pxe-service fixes (PRs #23/#24), all G7 nodes netboot the Warewulf
image. But nodes **1, 3, 4, 5, 6** come up `DOWN+INVALID_REG` (Slurm reason `Low TmpDisk`)
because `/localscratch` never mounts. node-8 and node-9 are `IDLE` (clean disks).

### Root cause (verified on node-1)

Warewulf generates the node Ignition config from `wwctl` disk settings in
`scripts/ww-register-nodes.sh`. For G7 nodes it sets `--diskwipe` (→ Ignition `WipeTable: true`)
but **no filesystem-level wipe** on the swap/scratch filesystems. On a node whose NVMe still
carries a *stale* filesystem from a prior life, Ignition's `createFilesystems` finds the swap
partition (`/dev/disk/by-partlabel/swap` = `nvme0n1p1`) formatted **ext4** instead of swap, and:

```
ignition: filesystem at "/dev/disk/by-partlabel/swap" is not of the correct type, label, or UUID
          (found ext4, "", …) and a filesystem wipe was not requested
systemd: Dependency failed for /localscratch.
systemd: localscratch.mount: Job localscratch.mount/start failed with result 'dependency'.
```

The failed disk stage cascades to break the `localscratch.mount` dependency → `/localscratch`
unmounted → slurmd reports a tiny TmpDisk → Slurm marks the node `INVALID_REG`. node-8 avoids
this only because its NVMe was genuinely cleared during a full reprovision; the layout (swap +
scratch partitions) matches, so `WipeTable` does not recreate it, leaving the stale fs in place.

`wwctl node set` exposes the missing knob: **`--fswipe`** ("wipe file system at boot" → Ignition
`WipeFilesystem: true`). node-1's current config shows `Disks[…].WipeTable=true` but no
`WipeFilesystem` on either `FileSystems[…]` entry.

## Change

Single file: `scripts/ww-register-nodes.sh`, **G7 (`else`) branch only** (the NVMe path used by
nodes 1,3,4,5,6,8). Add `--fswipe` to **both** filesystem definitions:

```sh
run wwctl node set "$node" --yes \
  --diskname /dev/nvme0n1 --diskwipe \
  --partname swap --partsize 16384 --partcreate --partnumber 1 \
  --fsname swap --fsformat swap --fspath swap --fswipe
run wwctl node set "$node" --yes \
  --diskname /dev/nvme0n1 \
  --partname scratch --partcreate --partnumber 2 \
  --fsname scratch --fsformat ext4 --fspath /localscratch --fswipe
```

This makes Ignition reformat both filesystems every boot regardless of prior on-disk state.
Both are ephemeral (swap; node-local scratch), so clean-on-boot is correct and removes the
entire stale-filesystem failure class.

**node-9 (the special `if` branch) is intentionally left unchanged** — it is the one known-good
node, and the user opted not to alter its boot behavior. The same latent risk exists there in
principle; if it ever surfaces, the same `--fswipe` applies.

## Apply + validate (live)

1. Run the updated `ww-register-nodes.sh` on the head, then `wwctl overlay build`. Confirm
   `wwctl node list kvm-node-1 -a | grep -i wipefilesystem` shows `WipeFilesystem true` on the
   swap and scratch filesystems (and on the other G7 nodes).
2. Reboot **nodes 1, 3, 4, 5, 6, and 8** from the workstation via `ipmitool` (iLO password
   supplied per-session, never stored). These nodes run the WW image from RAM and do no useful
   work (1,3,4,5,6 are `DOWN+INVALID_REG`); the old OS on `sda2` is untouched. node-8 is rebooted
   to confirm the change is safe/idempotent on an already-working node.
3. **Pass:** each rebooted node mounts `/localscratch` (ext4 on `nvme0n1p2`), slurmd registers
   with the configured TmpDisk, and Slurm shows `State=IDLE` (in `compute`/`mpi`). node-8 returns
   to `IDLE` after reformatting its scratch (ephemeral — harmless).

## Testing

No dnsmasq/iPXE/Ignition unit-test harness in this repo. Offline verification: `bash -n
scripts/ww-register-nodes.sh` (syntax) + grep that `--fswipe` is on both G7 filesystem lines and
the G7 branch only (node-9 lines unchanged). The authoritative check is the live reboot →
`/localscratch` mounted → `IDLE`.

## Scope / non-goals

- Only the two `--fswipe` additions in the G7 branch of `ww-register-nodes.sh`.
- No change to partition layout, the proxyDHCP/PXE config, node-9, or anything on the SATA disk
  (`sda`) where the old OS lives.
- Re-running `ww-register-nodes.sh` re-applies disk config to all nodes; node-8/node-9 are
  unaffected except node-8 gains `--fswipe` (its next reboot reformats scratch — intended).
