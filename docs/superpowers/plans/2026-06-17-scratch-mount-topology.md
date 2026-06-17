# Scratch-mount Topology Fix Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Decouple node-local scratch to `/localscratch` and convert the BeeGFS binds to overlay-safe automount units, so compute nodes leave `DRAIN` and stay schedulable even when the storage tier is down.

**Architecture:** Node-local scratch moves off the nested `/scratch/local` path to a top-level `/localscratch`, removing the dependency-failure and systemd ordering cycle that the nesting caused. The three BeeGFS shared trees (`/scratch`, `/home`, `/opt/ohpc/pub`) become systemd `.automount` + `.mount` unit pairs in `/etc/systemd/system/` (overlay-immune on Warewulf compute nodes), enabling only the `.automount` so boot blocks on nothing and the trees mount on first access once the tier is up.

**Tech Stack:** Bash provisioning scripts (`scripts/*.sh`) with grep-based offline DRY_RUN tests, Warewulf 4.7 (`wwctl`), Ansible Jinja2 templates, systemd mount/automount units, Slurm `slurm.conf`/`job_container.conf`.

**Spec:** `docs/superpowers/specs/2026-06-17-scratch-mount-topology-design.md`

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `scripts/ww-register-nodes.sh` | Warewulf node registration + ignition disk layout | rename local-scratch `--fspath` to `/localscratch` (×3) |
| `scripts/test-ww-register-nodes.sh` | offline DRY_RUN assertions for the above | assert `/localscratch[2]`, forbid legacy `/scratch/local` |
| `scripts/ww-build-image.sh` | builds the golden compute image | BeeGFS binds → automount unit pairs; add `/localscratch*` mkdir; enable `.automount` units |
| `scripts/test-ww-build-image.sh` | offline DRY_RUN assertions for the above | assert unit pairs + enable line + mkdir |
| `ansible/roles/head/templates/slurm.conf.j2` | Slurm config served to compute nodes | `TmpFS=/localscratch` |
| `ansible/roles/head/templates/job_container.conf.j2` | per-job private `/tmp` base path | `BasePath=/localscratch` |

Tasks 1–3 are offline code changes with tests. Task 4 is the live acceptance test on node-9 (requires head-node access + IPMI/SSH credentials — run interactively with the operator).

---

## Task 1: Rename node-local scratch path in node registration

**Files:**
- Modify: `scripts/ww-register-nodes.sh:74,82,91`
- Test: `scripts/test-ww-register-nodes.sh`

- [ ] **Step 1: Update the test assertions to expect `/localscratch`**

In `scripts/test-ww-register-nodes.sh`, replace the node-9 2TB scratch assertion (line 41) and add G7 + scratch2 + regression assertions. The block currently reads:

```bash
check "node-9 scratch on stable WWN (2TB)" 'wwctl node set kvm-node-9 .*--diskname /dev/disk/by-id/wwn-0x5002538e9970fcac .*--fspath /scratch/local' "$OUT"
check "node-9 swap+scratch2 on stable WWN (250GB)" 'wwctl node set kvm-node-9 .*--diskname /dev/disk/by-id/wwn-0x50025388a08b0744' "$OUT"
```

Replace those two lines with:

```bash
check "node-9 scratch on stable WWN (2TB) at /localscratch" 'wwctl node set kvm-node-9 .*--diskname /dev/disk/by-id/wwn-0x5002538e9970fcac .*--fspath /localscratch$' "$OUT"
check "node-9 swap+scratch2 on stable WWN (250GB)" 'wwctl node set kvm-node-9 .*--diskname /dev/disk/by-id/wwn-0x50025388a08b0744' "$OUT"
check "node-9 scratch2 at /localscratch2" 'wwctl node set kvm-node-9 .*--partname scratch2 .*--fspath /localscratch2' "$OUT"
check "G7 scratch at /localscratch" 'wwctl node set kvm-node-1 .*--fsname scratch .*--fspath /localscratch$' "$OUT"
check_not "no legacy nested /scratch/local fspath" '--fspath /scratch/local' "$OUT"
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `./scripts/test-ww-register-nodes.sh`
Expected: FAIL — `node-9 scratch ... at /localscratch` and the new G7/scratch2 checks fail (script still emits `/scratch/local`), and `no legacy nested /scratch/local fspath` fails.

- [ ] **Step 3: Update the three `--fspath` values in the script**

In `scripts/ww-register-nodes.sh`, change the node-9 big-disk line (74):

```bash
    run wwctl node set "$node" --yes \
      --diskname "$big" --diskwipe \
      --partname scratch --partcreate --partnumber 1 \
      --fsname scratch --fsformat ext4 --fspath /localscratch
```

the node-9 scratch2 line (82):

```bash
    run wwctl node set "$node" --yes \
      --diskname "$small" \
      --partname scratch2 --partcreate --partnumber 2 \
      --fsname scratch2 --fsformat ext4 --fspath /localscratch2
```

and the G7 branch line (91):

```bash
    run wwctl node set "$node" --yes \
      --diskname /dev/nvme0n1 \
      --partname scratch --partcreate --partnumber 2 \
      --fsname scratch --fsformat ext4 --fspath /localscratch
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `./scripts/test-ww-register-nodes.sh`
Expected: `ALL PASS`

- [ ] **Step 5: Commit**

```bash
git add scripts/ww-register-nodes.sh scripts/test-ww-register-nodes.sh
git commit -m "fix(scripts): register node-local scratch at /localscratch (off nested path)"
```

---

## Task 2: Convert BeeGFS binds to automount unit pairs + add localscratch mkdir

**Files:**
- Modify: `scripts/ww-build-image.sh:101-118,131`
- Test: `scripts/test-ww-build-image.sh:32`

- [ ] **Step 1: Update the test assertions for the new image shape**

In `scripts/test-ww-build-image.sh`, change the bind-target-dirs assertion (line 32) from:

```bash
check "creates bind-mount target dirs"       'mkdir -p /home /scratch /opt/ohpc/pub' "$OUT"
```

to:

```bash
check "creates bind + localscratch target dirs" 'mkdir -p /home /scratch /opt/ohpc/pub /localscratch /localscratch2' "$OUT"
```

Then add the following assertions immediately after that line:

```bash
check "scratch automount unit written"       'WRITE [^:]*/etc/systemd/system/scratch\.automount:' "$OUT"
check "home automount unit written"          'WRITE [^:]*/etc/systemd/system/home\.automount:' "$OUT"
check "opt-ohpc-pub automount unit written"  'WRITE [^:]*/etc/systemd/system/opt-ohpc-pub\.automount:' "$OUT"
check "scratch bind .mount unit written"     'WRITE [^:]*/etc/systemd/system/scratch\.mount: \[Unit\]' "$OUT"
check "bind mount requires beegfs client"    '^Requires=beegfs-client\.service' "$OUT"
check "automount section declared"           '^\[Automount\]' "$OUT"
check "enables automount units"              'systemctl enable .*home\.automount scratch\.automount opt-ohpc-pub\.automount' "$OUT"
check_not "does not enable raw bind .mount units" 'systemctl enable [^;]*scratch\.mount' "$OUT"
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `./scripts/test-ww-build-image.sh`
Expected: FAIL — the mkdir pattern, the `.automount` WRITE checks, `[Automount]`, and the automount enable check all fail (script still writes single `.mount` units and enables them).

- [ ] **Step 3: Replace the bind-unit loop with automount unit pairs**

In `scripts/ww-build-image.sh`, replace the entire loop and the mkdir line (currently lines 101–118):

```bash
for m in "home /home" "scratch /scratch" "opt-ohpc-pub /opt/ohpc/pub"; do
  sub="${m%% *}"; where="${m##* }"
  unit="$(echo "${where#/}" | tr '/' '-').mount"
  write "/etc/systemd/system/${unit}" <<EOF
[Unit]
Requires=beegfs-client.service
After=beegfs-client.service
[Mount]
What=/mnt/beegfs/${sub}
Where=${where}
Type=none
Options=bind
[Install]
WantedBy=multi-user.target
EOF
done
# bind-mount targets must exist in the image or the .mount units fail to activate
inchroot "mkdir -p /home /scratch /opt/ohpc/pub"
```

with:

```bash
# BeeGFS shared trees: an .automount + .mount pair per path, written as systemd units
# (NOT /etc/fstab — Warewulf's wwinit overlay regenerates the node's fstab at boot and
# would clobber image-baked entries; units in /etc/systemd/system survive the overlay).
# Only the .automount is enabled: it blocks nothing at boot, and the .mount it triggers
# requires beegfs-client, so a down storage tier never fails the boot or holds the node.
for m in "home /home" "scratch /scratch" "opt-ohpc-pub /opt/ohpc/pub"; do
  sub="${m%% *}"; where="${m##* }"
  base="$(echo "${where#/}" | tr '/' '-')"
  write "/etc/systemd/system/${base}.mount" <<EOF
[Unit]
Requires=beegfs-client.service
After=beegfs-client.service
[Mount]
What=/mnt/beegfs/${sub}
Where=${where}
Type=none
Options=bind
EOF
  write "/etc/systemd/system/${base}.automount" <<EOF
[Unit]
Description=Automount BeeGFS ${sub}
[Automount]
Where=${where}
[Install]
WantedBy=multi-user.target
EOF
done
# automount targets + node-local scratch mountpoints must exist in the image
inchroot "mkdir -p /home /scratch /opt/ohpc/pub /localscratch /localscratch2"
```

- [ ] **Step 4: Update the `systemctl enable` line to enable the automount units**

In `scripts/ww-build-image.sh` (line 131), change:

```bash
inchroot 'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client home.mount scratch.mount opt-ohpc-pub.mount; systemctl disable firewalld 2>/dev/null || true'
```

to:

```bash
inchroot 'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client home.automount scratch.automount opt-ohpc-pub.automount; systemctl disable firewalld 2>/dev/null || true'
```

- [ ] **Step 5: Run the test to verify it passes**

Run: `./scripts/test-ww-build-image.sh`
Expected: `ALL PASS`

- [ ] **Step 6: Commit**

```bash
git add scripts/ww-build-image.sh scripts/test-ww-build-image.sh
git commit -m "fix(scripts): BeeGFS binds as overlay-safe automount units; add /localscratch targets"
```

---

## Task 3: Point Slurm TmpFS and job-container base at /localscratch

**Files:**
- Modify: `ansible/roles/head/templates/slurm.conf.j2:21`
- Modify: `ansible/roles/head/templates/job_container.conf.j2:3`

There is no template test harness in this repo; use a grep check as the failing/passing gate.

- [ ] **Step 1: Verify the templates still carry the legacy path (gate "fails")**

Run:
```bash
grep -n 'TmpFS=/localscratch' ansible/roles/head/templates/slurm.conf.j2; \
grep -n 'BasePath=/localscratch' ansible/roles/head/templates/job_container.conf.j2
```
Expected: no output (neither file has `/localscratch` yet) — confirms the change is needed.

- [ ] **Step 2: Update `slurm.conf.j2`**

In `ansible/roles/head/templates/slurm.conf.j2`, change line 21 from:

```
TmpFS=/scratch/local
```

to:

```
TmpFS=/localscratch
```

- [ ] **Step 3: Update `job_container.conf.j2`**

In `ansible/roles/head/templates/job_container.conf.j2`, change line 3 from:

```
BasePath=/scratch/local
```

to:

```
BasePath=/localscratch
```

- [ ] **Step 4: Verify both files now reference `/localscratch` and the legacy path is gone (gate "passes")**

Run:
```bash
grep -n 'TmpFS=/localscratch' ansible/roles/head/templates/slurm.conf.j2 && \
grep -n 'BasePath=/localscratch' ansible/roles/head/templates/job_container.conf.j2 && \
! grep -rn '/scratch/local' ansible/roles/head/templates/slurm.conf.j2 ansible/roles/head/templates/job_container.conf.j2 && \
echo "TEMPLATES OK"
```
Expected: two matching lines printed, then `TEMPLATES OK`.

- [ ] **Step 5: Commit**

```bash
git add ansible/roles/head/templates/slurm.conf.j2 ansible/roles/head/templates/job_container.conf.j2
git commit -m "fix(ansible): Slurm TmpFS + job-container BasePath -> /localscratch"
```

---

## Task 4: Live acceptance on node-9 (requires head-node access + credentials)

**This task runs against live hardware. It needs the head node (`kvm-node-12`) and node-9 IPMI/SSH credentials. Per project policy, do NOT store credentials — ask the operator for them at the start of this task.** All commands below run on the head node as root unless noted.

- [ ] **Step 1: Apply the head-side config and rebuild the image + overlay**

Run the head Ansible (so `slurm.conf`/`job_container.conf` deploy), then rebuild the image and overlays. The inventory is auto-resolved from `ansible/ansible.cfg` (`inventory/hosts.ini`); plays are scoped by host group, so limit to `head`:
```bash
( cd ansible && ansible-playbook site.yml --limit head )
HEAD_IP=192.168.5.31 DNS="<resolvers-from-preflight runbook>" ./scripts/ww-build-image.sh
```
Expected: the head play completes (`slurm.conf`, `job_container.conf` updated); image `rocky9` rebuilds without error, final line `image 'rocky9' built.`

- [ ] **Step 2: Re-register node-9's disk layout with the new paths**

node-9 scratch is empty (no jobs have run), so a clean re-register is safe even though
the 2TB disk carries `--diskwipe`:
```bash
wwctl node delete kvm-node-9 --yes
GATEWAY=192.168.5.1 EXCLUDE="kvm-node-1 kvm-node-3 kvm-node-4 kvm-node-5 kvm-node-6 kvm-node-8 kvm-node-10 kvm-node-11 kvm-node-12" \
  ./scripts/ww-register-nodes.sh
wwctl overlay build
wwctl node list -a kvm-node-9 | grep -i fspath
```
Expected: node-9's filesystems show `/localscratch` (2TB) and `/localscratch2` (250GB), no `/scratch/local`.

- [ ] **Step 3: Reboot node-9 to provision + boot the new image**

Reboot via IPMI (or `wwctl power cycle kvm-node-9` if configured). Wait for it to PXE-boot the rebuilt image.

- [ ] **Step 4: Verify node-local scratch mounts independently of BeeGFS**

SSH to node-9 and check:
```bash
findmnt /localscratch
df -h /localscratch
```
Expected: `/localscratch` is an ext4 mount of the 2TB disk (~1.8T), mounted regardless of BeeGFS state.

- [ ] **Step 5: Verify no ordering cycle and no failed mounts**

On node-9:
```bash
journalctl -b | grep -i 'ordering cycle' || echo "no ordering cycle"
systemctl --failed
systemctl status scratch.automount home.automount opt-ohpc-pub.automount --no-pager
```
Expected: `no ordering cycle`; no failed units; the three `.automount` units are `active (waiting)`.

- [ ] **Step 6: Verify the node clears DRAIN and stays UP**

On the head:
```bash
scontrol update nodename=kvm-node-9 state=resume reason=scratch-fix
sleep 5
scontrol show node kvm-node-9 | grep -E 'State|TmpDisk'
```
Expected: `State=IDLE` (not `DRAIN`/`INVAL`), `TmpDisk` ~1800000 — node stays UP (TmpDisk satisfied).

- [ ] **Step 7: Verify automount recovers shared trees with no reboot (if the BeeGFS tier is up)**

If/when the BeeGFS storage tier is reachable, on node-9:
```bash
ls /scratch >/dev/null && findmnt /scratch
```
Expected: the first access triggers the bind; `findmnt /scratch` then shows `/mnt/beegfs/scratch` — mounted on demand without a reboot. (If the tier is down, `/scratch` simply stays an idle automount point and the node remains schedulable — also a pass.)

- [ ] **Step 8: Record the outcome**

Update the project memory note `next-task-scratch-mount.md` (or delete it if fully resolved) to reflect that node-9 is `IDLE` and the scratch topology is fixed.

---

## Notes for the implementer

- Tasks 1–3 are pure offline edits — each has a self-contained failing→passing test gate and a commit. Run them in order; they are independent but Task 4 depends on all three.
- The DRY_RUN tests are grep-based; if a pattern needs tweaking because the script's echo spacing differs, fix the pattern to match real output rather than weakening the assertion.
- Task 4 is operational and interactive; treat each verification step's "Expected" as a gate — if any fails, stop and debug before resuming the node (use `superpowers:systematic-debugging`).
