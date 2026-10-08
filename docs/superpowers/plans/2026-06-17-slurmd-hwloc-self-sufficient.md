# slurmd Self-Sufficiency (base hwloc-libs) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Install base `hwloc-libs` in the compute image so slurmd's `libhwloc.so.15` resolves from `/usr/lib64` and the daemon starts even when the BeeGFS-shadowed `/opt/ohpc/pub` is unavailable.

**Architecture:** slurmd's RPATH is `/usr/lib64/slurm:/opt/ohpc/pub/libs/hwloc/lib`; its `libhwloc.so.15` (from `hwloc-ohpc`) lives only under the BeeGFS automount `/opt/ohpc/pub`. Adding base `hwloc-libs` puts `libhwloc.so.15` in `/usr/lib64` (ld.so.cache), which the linker falls through to when the ohpc RPATH dir is empty (storage down). Same soname (`.15`), so it loads; the live run verifies no symbol mismatch.

**Tech Stack:** Bash provisioning scripts with grep-based DRY_RUN tests, Warewulf 4.7, `dnf --installroot`, the cluster SSH key for the live node-9 run.

**Spec:** `docs/superpowers/specs/2026-06-17-slurmd-hwloc-self-sufficient-design.md`

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `scripts/ww-build-image.sh` | builds the golden compute image | add `hwloc-libs` to the `dnf --installroot … install` list |
| `scripts/test-ww-build-image.sh` | offline DRY_RUN assertions | assert `hwloc-libs` is installed |
| `scripts/reprovision-node.sh` | re-provision + verify a node | add a `slurmd is-active` gate to the on-node verify |

Task 1 and Task 2 are independent offline edits. Task 3 is the live acceptance on node-9 (reuses `reprovision-node.sh`); it depends on both.

---

## Task 1: Add base hwloc-libs to the compute image

**Files:**
- Modify: `scripts/ww-build-image.sh` (the `dnf --installroot … install` package list, ~line 66-68)
- Test: `scripts/test-ww-build-image.sh` (after line 27)

- [ ] **Step 1: Add the failing test assertion**

In `scripts/test-ww-build-image.sh`, immediately after the line:
```bash
check "installs the slurmd daemon"           'slurm-slurmd-ohpc' "$OUT"
```
add:
```bash
check "installs base hwloc-libs (unshadowed slurmd lib)" 'hwloc-libs' "$OUT"
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `./scripts/test-ww-build-image.sh`
Expected: FAIL — `installs base hwloc-libs (unshadowed slurmd lib)` fails (the dnf list does not yet contain `hwloc-libs`).

- [ ] **Step 3: Add hwloc-libs to the dnf install list**

In `scripts/ww-build-image.sh`, the install command currently reads:
```bash
run dnf --installroot="$CHROOT" --setopt=reposdir=/etc/yum.repos.d --releasever=9 -y install \
  kernel ohpc-base-compute slurm-slurmd-ohpc munge lmod-ohpc chrony \
  apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make ignition
```
Change the first package line to insert `hwloc-libs` right after `slurm-slurmd-ohpc` (so the system `libhwloc.so.15` accompanies the daemon that needs it):
```bash
run dnf --installroot="$CHROOT" --setopt=reposdir=/etc/yum.repos.d --releasever=9 -y install \
  kernel ohpc-base-compute slurm-slurmd-ohpc hwloc-libs munge lmod-ohpc chrony \
  apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make ignition
```
Do not change any other part of the command.

- [ ] **Step 4: Run the test to verify it passes**

Run: `./scripts/test-ww-build-image.sh`
Expected: `ALL PASS`

- [ ] **Step 5: Commit**

```bash
git add scripts/ww-build-image.sh scripts/test-ww-build-image.sh
git commit -m "fix(scripts): install base hwloc-libs so slurmd starts without /opt/ohpc/pub"
```

---

## Task 2: Gate on slurmd being active in reprovision-node.sh

**Files:**
- Modify: `scripts/reprovision-node.sh` (the "5/6 verify" block, after the automount loop)

This operational script has no offline test harness (its on-node checks need a real node, and `DRY_RUN` exits before the verify stage). Verification here is a syntax check plus confirming the gate is present; the assertion itself is exercised by the Task 3 live run.

- [ ] **Step 1: Add the slurmd-active gate**

In `scripts/reprovision-node.sh`, find the end of the automount verification loop and the start of the resume section:
```bash
for u in scratch.automount home.automount opt-ohpc-pub.automount; do
  st="$("${NSSH[@]}" "systemctl is-active $u" 2>/dev/null || true)"
  echo "  $u: ${st:-unknown}"
  case "$st" in active|activating) : ;; *) die "$u not armed on ${NODE} (state: ${st:-unknown})" ;; esac
done

# 6. Resume in Slurm and confirm it stays out of DRAIN/INVAL.
say "6/6 resume ${NODE} in Slurm and confirm state"
```
Insert the slurmd gate between the `done` and the `# 6. Resume` comment, so the block becomes:
```bash
for u in scratch.automount home.automount opt-ohpc-pub.automount; do
  st="$("${NSSH[@]}" "systemctl is-active $u" 2>/dev/null || true)"
  echo "  $u: ${st:-unknown}"
  case "$st" in active|activating) : ;; *) die "$u not armed on ${NODE} (state: ${st:-unknown})" ;; esac
done

# slurmd itself must be running — a node can register yet be unusable (e.g. a missing
# runtime library leaves it IDLE+NOT_RESPONDING). Gate on it explicitly.
sd="$("${NSSH[@]}" "systemctl is-active slurmd" 2>/dev/null || true)"
echo "  slurmd: ${sd:-unknown}"
[ "$sd" = active ] || die "slurmd not active on ${NODE} (state: ${sd:-unknown}) — see 'journalctl -u slurmd' on ${NODE_IP}"

# 6. Resume in Slurm and confirm it stays out of DRAIN/INVAL.
say "6/6 resume ${NODE} in Slurm and confirm state"
```

- [ ] **Step 2: Verify syntax and that the gate is present**

Run:
```bash
bash -n scripts/reprovision-node.sh && echo "syntax OK"
grep -n 'systemctl is-active slurmd' scripts/reprovision-node.sh && \
grep -n 'slurmd not active on' scripts/reprovision-node.sh && echo "GATE PRESENT"
```
Expected: `syntax OK`, two matching grep lines, then `GATE PRESENT`.

- [ ] **Step 3: Commit**

```bash
git add scripts/reprovision-node.sh
git commit -m "feat(scripts): gate reprovision-node.sh on slurmd being active"
```

---

## Task 3: Live acceptance on node-9 (slurmd starts with BeeGFS down)

**Runs against live hardware** using `/home/admin/.ssh/fiehnlab_cluster_ed25519` (root on the head, `128.120.143.172`). Commands run on the head from `/root/cluster`. The BeeGFS storage tier is expected to be **down** (that is the condition under test).

- [ ] **Step 1: Get the branch onto the head**

From the workstation:
```bash
git bundle create /tmp/hwloc.bundle fix/slurmd-hwloc-self-sufficient
scp -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no /tmp/hwloc.bundle root@128.120.143.172:/root/cluster/
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 \
  'cd /root/cluster && git fetch /root/cluster/hwloc.bundle fix/slurmd-hwloc-self-sufficient && git checkout -B fix/slurmd-hwloc-self-sufficient FETCH_HEAD && git log --oneline -1'
```
Expected: branch tip is the Task 2 commit.

- [ ] **Step 2: Rebuild the image (now installs hwloc-libs)**

On the head:
```bash
cd /root/cluster
HEAD_IP=192.168.5.31 DNS="192.168.5.1" ./scripts/ww-build-image.sh 2>&1 | tail -3
ls -l /srv/warewulf/chroots/rocky9/rootfs/usr/lib64/libhwloc.so.15*
```
Expected: image builds; `libhwloc.so.15` now present under the chroot's `/usr/lib64` (provided by base hwloc-libs).

- [ ] **Step 3: Reprovision node-9 — slurmd-active gate must pass**

On the head:
```bash
./scripts/reprovision-node.sh kvm-node-9
```
Expected: runs to completion with `slurmd: active` in the verify output and a final `PASS: kvm-node-9 …` line. (Previously this would have shown `IDLE+NOT_RESPONDING`; the new gate would have caught a still-failing slurmd.)

- [ ] **Step 4: Confirm slurmd resolves hwloc from /usr/lib64 and node is plain IDLE**

On the head:
```bash
ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.5.28 '
  systemctl is-active slurmd;
  ldd /usr/sbin/slurmd | grep -i hwloc;
  systemctl is-active beegfs-client.service || true'
scontrol show node kvm-node-9 | tr ' ' '\n' | grep -E '^State=|^TmpDisk='
```
Expected: slurmd `active`; `libhwloc.so.15 => /usr/lib64/libhwloc.so.15`; `beegfs-client` `failed` (tier down, confirming the fix works in the degraded case); `State=IDLE` with no `NOT_RESPONDING`, `TmpDisk=1800000`.

- [ ] **Step 5: If slurmd still fails (undefined-symbol fallback)**

Only if Step 3/4 show slurmd failing with an `undefined symbol` error (base hwloc 2.4 too old): stop and switch to spec Approach B — in `scripts/ww-build-image.sh`, after the dnf install, copy the OpenHPC lib into the first RPATH dir:
```bash
inchroot 'install -D /opt/ohpc/pub/libs/hwloc/lib/libhwloc.so.15.10.2 /usr/lib64/slurm/libhwloc.so.15.10.2 && ln -sf libhwloc.so.15.10.2 /usr/lib64/slurm/libhwloc.so.15'
```
Then rebuild + reprovision and re-verify. (Do not do this unless Step 4 proves the base lib is insufficient.)

- [ ] **Step 6: Record outcome**

Update memory `slurmd-deps-on-beegfs-opt-ohpc.md` to note the fix is applied and node-9 reaches plain `IDLE` with slurmd active while BeeGFS is down.

---

## Notes for the implementer

- Tasks 1 and 2 are offline; run them in order. Task 3 depends on both and reuses `scripts/reprovision-node.sh` — its `slurmd is-active` gate (added in Task 2) plus the existing cycle/mount gates are the acceptance test.
- Expect `State=IDLE` to briefly read `IDLE+NOT_RESPONDING` immediately post-reboot while slurmctld re-hears from slurmd; Step 4 should be checked after it settles (a few seconds). The distinguishing failure is `slurmd` not `active` — that is the real gate.
- After Task 3 passes, ship via `/gw:merge-it --skip-presentation` (GitGuardian advisory, `main` unprotected — squash-merge keeps history clean).
- Roll to other G7 nodes with `./scripts/reprovision-node.sh kvm-node-<N>` as each is brought into service.
