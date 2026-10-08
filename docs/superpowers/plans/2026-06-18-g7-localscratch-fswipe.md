# G7 localscratch fswipe Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make G7 nodes 1,3,4,5,6 (and 8) provision cleanly to Slurm `IDLE` by having Warewulf/Ignition **wipe** the swap and scratch filesystems at boot, so a stale on-disk filesystem can no longer fail the disk stage and leave `/localscratch` unmounted (`Low TmpDisk` → `DOWN+INVALID_REG`).

**Architecture:** One-line-per-filesystem change in `scripts/ww-register-nodes.sh` (G7 `else` branch only): add `--fswipe` to the swap and scratch filesystem definitions → Warewulf emits Ignition `WipeFilesystem: true`. Then apply the new disk config to the already-registered G7 nodes via `wwctl node set` (the whole script can't be re-run — `wwctl node add` errors on existing nodes), rebuild the overlay, and reboot nodes 1,3,4,5,6,8 to validate.

**Tech Stack:** Warewulf 4.7 (`wwctl`), Ignition disk provisioning, dnsmasq proxyDHCP/PXE, Slurm, the cluster SSH key (head), workstation `ipmitool` (G7 BMCs on `192.168.40.x`, user `admin`).

**Spec:** `docs/superpowers/specs/2026-06-18-g7-localscratch-fswipe-design.md`

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `scripts/ww-register-nodes.sh` | generates each node's Warewulf disk/Ignition config | add `--fswipe` to the G7 swap + scratch filesystems; fix the now-stale header comment |

Task 1 is an offline edit (syntax + grep-gated). Tasks 2–3 are the live apply + node reboots/validation, driven directly (they need the head and the iLO password). No unit-test harness exists for this; verification is `bash -n` + grep offline, then the live `/localscratch`-mounted / `IDLE` check.

---

## Task 1: Add `--fswipe` to the G7 filesystems (offline)

**Files:**
- Modify: `scripts/ww-register-nodes.sh`

- [ ] **Step 1: Confirm `--fswipe` is absent (gate "fails")**

Run:
```bash
grep -c -- '--fswipe' scripts/ww-register-nodes.sh
```
Expected: `0`.

- [ ] **Step 2: Add `--fswipe` to the G7 swap filesystem**

In `scripts/ww-register-nodes.sh`, the G7 (`else`) branch has this block. Find:
```sh
    run wwctl node set "$node" --yes \
      --diskname /dev/nvme0n1 --diskwipe \
      --partname swap --partsize 16384 --partcreate --partnumber 1 \
      --fsname swap --fsformat swap --fspath swap
    run wwctl node set "$node" --yes \
      --diskname /dev/nvme0n1 \
      --partname scratch --partcreate --partnumber 2 \
      --fsname scratch --fsformat ext4 --fspath /localscratch
```
and change the two `--fsname …` lines to append `--fswipe`:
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
**Do NOT touch the `if [ "$node" = "kvm-node-9" ]` branch above it** — node-9 keeps its current (non-wiping) filesystems.

- [ ] **Step 3: Fix the now-stale header comment**

Near the top of the file, find:
```sh
# Scratch filesystems are NOT wiped on reboot (persistent); recreated only if missing.
```
and change it to:
```sh
# G7 swap + scratch filesystems are WIPED on every boot (--fswipe / Ignition WipeFilesystem):
# both are ephemeral, and a stale on-disk fs would otherwise fail Ignition's disk stage and
# leave /localscratch unmounted. node-9's filesystems are NOT wiped (persistent).
```

- [ ] **Step 4: Verify syntax + placement (gate "passes")**

Run:
```bash
bash -n scripts/ww-register-nodes.sh && echo "SYNTAX OK"
echo "--- --fswipe count (expect 2, both in the G7 branch) ---"
grep -c -- '--fswipe' scripts/ww-register-nodes.sh
echo "--- the two G7 fs lines now carry --fswipe ---"
grep -nE -- '--fsname (swap|scratch) .*--fswipe' scripts/ww-register-nodes.sh
echo "--- node-9 branch lines unchanged (must NOT contain --fswipe) ---"
awk '/if \[ "\$node" = "kvm-node-9" \]/{f=1} /^  else$/{f=0} f && /--fswipe/{print "LEAK:" $0}' scripts/ww-register-nodes.sh || true
```
Expected: `SYNTAX OK`; count `2`; two matching `--fsname swap … --fswipe` / `--fsname scratch … --fswipe` lines; **no** `LEAK:` output (node-9 branch clean).

- [ ] **Step 5: Commit**

```bash
git add scripts/ww-register-nodes.sh
git commit -m "fix(ww): wipe G7 swap+scratch filesystems at boot (Ignition fswipe) so /localscratch mounts"
```

---

## Task 2: Apply the new disk config to live G7 nodes + rebuild overlay

**Live (head).** Reached via the cluster key `/home/admin/.ssh/fiehnlab_cluster_ed25519` (root@`128.120.143.172`). The whole `ww-register-nodes.sh` cannot be re-run (its `wwctl node add` aborts on already-registered nodes), so apply the updated `wwctl node set` commands directly to the six G7 nodes. This changes only Warewulf config (no node reboot yet).

- [ ] **Step 1: Get the branch onto the head**

From the workstation:
```bash
git bundle create /tmp/fswipe.bundle fix/g7-localscratch-fswipe
scp -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no /tmp/fswipe.bundle root@128.120.143.172:/root/cluster/
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 \
  'cd /root/cluster && git fetch /root/cluster/fswipe.bundle fix/g7-localscratch-fswipe && git checkout -B fix/g7-localscratch-fswipe FETCH_HEAD && git log --oneline -1'
```
Expected: branch tip is the Task 1 commit.

- [ ] **Step 2: Set `--fswipe` on the swap + scratch filesystems of each G7 node**

On the head, loop over the six G7 nodes (1,3,4,5,6,8) and re-issue the two `wwctl node set` commands (idempotent: `--partcreate` only creates if missing; this just adds `WipeFilesystem`):
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  set -e
  for n in 1 3 4 5 6 8; do
    node="kvm-node-$n"
    wwctl node set "$node" --yes \
      --diskname /dev/nvme0n1 --diskwipe \
      --partname swap --partsize 16384 --partcreate --partnumber 1 \
      --fsname swap --fsformat swap --fspath swap --fswipe
    wwctl node set "$node" --yes \
      --diskname /dev/nvme0n1 \
      --partname scratch --partcreate --partnumber 2 \
      --fsname scratch --fsformat ext4 --fspath /localscratch --fswipe
    echo "set fswipe on $node"
  done
  wwctl overlay build'
```
Expected: `set fswipe on kvm-node-1` … `kvm-node-8`; overlay build completes without error.

- [ ] **Step 3: Verify `WipeFilesystem true` on G7 nodes and NOT on node-9**

```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  echo "=== G7 (expect WipeFilesystem true on swap AND scratch) ==="
  for n in 1 3 4 5 6 8; do
    echo "-- kvm-node-$n --"
    wwctl node list "kvm-node-$n" -a | grep -iE "FileSystems.*(WipeFilesystem|Format|Path)"
  done
  echo "=== node-9 (expect NO WipeFilesystem true) ==="
  wwctl node list kvm-node-9 -a | grep -iE "FileSystems.*(WipeFilesystem|Format|Path)"'
```
Expected: each G7 node shows `FileSystems[…/swap].WipeFilesystem true` and `FileSystems[…/scratch].WipeFilesystem true`; node-9 shows its filesystems with **no** `WipeFilesystem true`.

---

## Task 3: Reboot nodes 1,3,4,5,6,8 and validate `IDLE`

**Live hardware.** G7 BMCs reachable only from the workstation (`VLAN 40`). iLO user `admin`; ask the operator for the password and pass it as `IPMI_PASSWORD` (never store it). BMC IP = cluster IP `192.168.5.(19+N)` → `192.168.40.(19+N)` (node-1→.40.20, node-3→.22, node-4→.23, node-5→.24, node-6→.25, node-8→.27). These nodes run the WW image from RAM and do no useful work; the old OS on `sda2` is untouched by a reboot.

- [ ] **Step 1: Power-cycle the six nodes from the workstation**

Operator supplies the iLO password. From the workstation:
```bash
export IPMI_PASSWORD='<G7 iLO password>'
for bmc in 20 22 23 24 25 27; do
  ipmitool -I lanplus -H "192.168.40.$bmc" -U admin -E chassis power reset
  echo "reset 192.168.40.$bmc"
done
unset IPMI_PASSWORD
```
Expected: `Chassis Power Control: Reset` for each.

- [ ] **Step 2: Wait for the nodes to boot the WW image and re-register**

G7 POST + provisioning takes a few minutes. On the head, wait for each node to mount `/localscratch` and for Slurm to clear `INVALID_REG`:
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  for _ in $(seq 1 40); do
    bad=0
    for n in 1 3 4 5 6 8; do
      st=$(scontrol show node "kvm-node-$n" 2>/dev/null | tr " " "\n" | grep "^State=" | cut -d= -f2)
      case "$st" in *IDLE*|*MIXED*|*ALLOCATED*) : ;; *) bad=1 ;; esac
    done
    [ "$bad" = 0 ] && break
    sleep 15
  done
  echo "wait loop done"'
```

- [ ] **Step 3: Validate each node — `/localscratch` mounted + slurmd active + `IDLE`**

```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  for n in 1 3 4 5 6 8; do
    node="kvm-node-$n"; ip="192.168.5.$((19+n))"
    st=$(scontrol show node "$node" 2>/dev/null | tr " " "\n" | grep -E "^State=|^TmpDisk=" | tr "\n" " ")
    fs=$(ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 \
      root@"$ip" "systemctl is-active slurmd; findmnt -no SOURCE,FSTYPE /localscratch" 2>/dev/null | tr "\n" " ")
    printf "%-12s %-40s %s\n" "$node" "$st" "$fs"
  done'
```
Expected: every node `State=IDLE`, `TmpDisk` ~900000, slurmd `active`, `/localscratch` = `/dev/nvme0n1p2 ext4`.

- [ ] **Step 4: Clean up + record outcome**

On the head: `rm -f /root/cluster/fswipe.bundle`.
Update memory `g7-nodes-run-old-os-do-not-reprovision.md`: the `Low TmpDisk` / `INVALID_REG` blocker is fixed via `--fswipe`; nodes 1,3,4,5,6,8 now reach Slurm `IDLE`; node-9 unchanged.

---

## Ship

After nodes 1,3,4,5,6,8 are verified `IDLE`, ship via `/gw:merge-it --skip-presentation` (GitGuardian advisory; `main` unprotected — squash-merge).

---

## Notes for the implementer

- Task 1 is offline (syntax + grep). Tasks 2–3 are live and must run in order; Task 3 depends on Task 2's overlay rebuild.
- The only state change is rebooting six nodes that are already idle/down — no useful work is lost, and the old OS on `sda` is not touched. There is no `--diskwipe`-of-sda anywhere in this change.
- If a node comes back still `INVALID_REG`, check `journalctl -b | grep -i 'localscratch\|by-partlabel'` on it: a remaining `Dependency failed for /localscratch` means the fs wipe didn't take — re-confirm `WipeFilesystem true` in `wwctl node list -a` and that the overlay was rebuilt before the reboot.
- node-8 is rebooted as part of validation; it will reformat its (currently mounted) scratch — expected and harmless.
