# slurmd self-sufficiency (base hwloc-libs) — design

**Date:** 2026-06-17
**Status:** approved (brainstorming) → ready for implementation plan
**Follows:** `2026-06-17-shared-mount-reconciliation-design.md` (BeeGFS shared mounts now
Warewulf fstab automount resources; ordering cycle fixed and merged).

## Problem

On node-9 (verified 2026-06-17, BeeGFS storage tier down), `slurmd` fails to start:

```
/usr/sbin/slurmd: error while loading shared libraries: libhwloc.so.15:
cannot open shared object file: No such file or directory
```

so the node sits `IDLE+NOT_RESPONDING` and cannot run jobs.

### Root cause

The OpenHPC `slurm-slurmd-ohpc` binary has
`RPATH = /usr/lib64/slurm:/opt/ohpc/pub/libs/hwloc/lib`. Its `libhwloc.so.15` comes from
`hwloc-ohpc`, which installs it into `/opt/ohpc/pub/libs/hwloc/lib` — a path that is now a
**BeeGFS automount** (per the shared-mount reconciliation). When the storage tier is down,
that tree is empty/inaccessible, so the only copy of `libhwloc.so.15` is unavailable and
slurmd exits 127. (It appeared to work in the first node-9 test only because the *old*
ordering cycle had deleted the `/opt/ohpc/pub` automount, leaving the image-local copy
visible — fixing the cycle removed that accidental shielding.)

An `ldd`/`readelf` sweep confirms `libhwloc.so.15` is the **only** not-found library and
the **only** library resolved via `/opt/ohpc/pub`; no other slurmd dependency lives on the
shared tree. So the fix scope is exactly hwloc.

This breaks the cluster's degradation goal: nodes should boot, join Slurm, and run
node-local-scratch jobs even when the storage tier is down (see
[[slurmd-deps-on-beegfs-opt-ohpc]], [[warewulf-overlay-nfs-overlap]]).

## Decision

Make slurmd self-sufficient by providing a `libhwloc.so.15` in a path that the BeeGFS
automount never shadows. Install the base **`hwloc-libs`** RPM in the compute image, which
places `libhwloc.so.15` in `/usr/lib64` (registered in `ld.so.cache`).

Linker behaviour: slurmd's RPATH is searched first (`/usr/lib64/slurm`, then
`/opt/ohpc/pub/libs/hwloc/lib`), then `ld.so.cache`.
- **Storage up:** the ohpc hwloc (exact 2.13, RPATH entry #2) is used — unchanged.
- **Storage down:** RPATH entry #2 is empty → linker falls through to
  `/usr/lib64/libhwloc.so.15` (base hwloc-libs) → slurmd starts.

Base Rocky 9 `hwloc-libs` is 2.4.1; OpenHPC slurmd was built against hwloc 2.13. Both carry
soname `libhwloc.so.15` (hwloc keeps one soname across 2.x), so the base lib loads. The
residual risk — slurmd referencing a symbol introduced after 2.4 — is small and is
explicitly checked by the live verification below; if it materialises, fall back to copying
the OpenHPC `libhwloc.so.15.10.2` into `/usr/lib64/slurm` (RPATH entry #1) at build time.

## Concrete changes

### `scripts/ww-build-image.sh`
- Add `hwloc-libs` to the `dnf --installroot … install` package list (alongside `kernel`,
  `ohpc-base-compute`, `slurm-slurmd-ohpc`, …). One token; no other change.

### `scripts/test-ww-build-image.sh`
- Add an assertion that the dnf install line includes `hwloc-libs`.

### `scripts/reprovision-node.sh` (verification hardening)
- Extend the on-node verify (step "5/6") to assert `systemctl is-active slurmd` is `active`
  and fail otherwise. Currently the script verifies mounts, the ordering cycle, and the
  Slurm state, but never checks that slurmd actually runs — which is exactly the gap that
  let node-9 reach `IDLE+NOT_RESPONDING` while passing. This makes "node usable" an
  explicit gate. `reprovision-node.sh` has no offline test harness, so the new assertion is
  exercised by the live run (Task 3), not a DRY_RUN test.

## Error handling / degradation
- **Storage down:** slurmd starts against `/usr/lib64/libhwloc.so.15`; node joins Slurm and
  is schedulable for node-local-scratch jobs. Shared trees remain armed automounts.
- **Storage up:** no behavioural change — slurmd resolves hwloc from the ohpc RPATH dir
  first (exact 2.13).
- **Symbol mismatch (base 2.4 too old):** slurmd would fail at load with an undefined
  symbol; caught by the live verification → fall back to Approach B (copy ohpc hwloc into
  `/usr/lib64/slurm`).

## Testing / verification
- **Offline:** `./scripts/test-ww-build-image.sh` → `ALL PASS` (asserts `hwloc-libs` in the
  dnf list and the existing build sequence).
- **Live on node-9** (reuse `scripts/reprovision-node.sh`): rebuild image, reprovision.
  With BeeGFS **down**, confirm:
  1. `systemctl is-active slurmd` = `active` (and the new in-script gate passes);
  2. `ldd /usr/sbin/slurmd` resolves `libhwloc.so.15 → /usr/lib64/libhwloc.so.15`;
  3. node reaches **plain `IDLE`** (no `NOT_RESPONDING`), `TmpDisk` satisfied;
  4. no regressions: still no ordering cycle, `/localscratch` mounted, automounts armed.

## Rollout note
Same per-node reprovision (`./scripts/reprovision-node.sh kvm-node-<N>`) applies the new
image to each node as it is brought into service.
