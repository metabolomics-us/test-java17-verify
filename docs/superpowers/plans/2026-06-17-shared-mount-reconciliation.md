# BeeGFS Shared-Mount Reconciliation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace Warewulf's default-profile NFS fstab resources with BeeGFS bind resources and drop the hand-written image bind units, eliminating the two systemd ordering cycles found during node-9 live verification.

**Architecture:** The BeeGFS shared mounts (`/home`, `/scratch`, `/opt/ohpc/pub`) move from hand-written `.automount`/`.mount` units baked into the image to Warewulf `default`-profile **fstab resources** in `/etc/warewulf/nodes.conf`. The `fstab` overlay renders them into each node's `/etc/fstab`; `systemd-fstab-generator` produces correct `_netdev`+automount units (no `Before=local-fs.target` ordering). Removing the stock `warewulf:/opt` NFS resource also makes `/opt` local again, killing the second cycle.

**Tech Stack:** Bash provisioning scripts with grep-based DRY_RUN tests, Warewulf 4.7 (`wwctl`, `nodes.conf` YAML), `python3` + PyYAML 5.4.1 (present on head and workstation), systemd-fstab-generator, BeeGFS.

**Spec:** `docs/superpowers/specs/2026-06-17-shared-mount-reconciliation-design.md`

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `scripts/ww-build-image.sh` | builds the golden compute image | **remove** the BeeGFS bind unit-pair loop + drop automounts from `systemctl enable`; keep mountpoint `mkdir` + service enablement |
| `scripts/test-ww-build-image.sh` | offline DRY_RUN assertions | invert: assert no `.mount`/`.automount` units written/enabled |
| `scripts/ww-set-shared-mounts.sh` | **new** — set default-profile fstab resources to the BeeGFS binds | create |
| `scripts/test-ww-set-shared-mounts.sh` | **new** — offline tests (dry-run intent + fixture YAML rewrite) | create |

Task 1 and Task 2 are independent offline changes. Task 3 is the live acceptance on node-9 (reuses `scripts/reprovision-node.sh`); it depends on both.

---

## Task 1: Drop hand-written BeeGFS bind units from the image

**Files:**
- Modify: `scripts/ww-build-image.sh` (the bind-unit block ~lines 101–129 and the `systemctl enable` line ~142)
- Test: `scripts/test-ww-build-image.sh` (lines 33–42)

- [ ] **Step 1: Update the test to assert the bind units are gone**

In `scripts/test-ww-build-image.sh`, replace the ten lines currently at 33–42 (the block from `check "scratch automount unit written"` through `check_not "does not enable raw bind .mount units"`) with:

```bash
check_not "no BeeGFS mount/automount units baked into image" 'WRITE [^:]*/etc/systemd/system/[a-z-]+\.(mount|automount)' "$OUT"
check "enables core services"                'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client' "$OUT"
check_not "does not enable bind automounts"  'systemctl enable [^;]*automount' "$OUT"
```

Leave line 32 (`check "creates bind + localscratch target dirs" ...`) unchanged — the mountpoints are still created.

- [ ] **Step 2: Run the test to verify it fails**

Run: `./scripts/test-ww-build-image.sh`
Expected: FAIL — `no BeeGFS mount/automount units baked into image` fails (script still writes them) and `does not enable bind automounts` fails (enable line still lists `*.automount`).

- [ ] **Step 3: Remove the bind-unit loop from the script**

In `scripts/ww-build-image.sh`, replace the entire block currently at lines 101–129 (the comment starting `# BeeGFS shared trees: an .automount + .mount pair…`, the `for m in …` loop, and the `mkdir` line after it):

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

with this (no bind units; mountpoints still created):

```bash
# BeeGFS shared trees (/home, /scratch, /opt/ohpc/pub) are NOT defined in the image.
# They are Warewulf default-profile fstab resources (scripts/ww-set-shared-mounts.sh),
# rendered into each node's /etc/fstab by the fstab overlay and turned into _netdev
# automount units by systemd-fstab-generator. The image only needs the mountpoints to
# exist and the beegfs client enabled (below).
inchroot "mkdir -p /home /scratch /opt/ohpc/pub /localscratch /localscratch2"
```

- [ ] **Step 4: Drop the bind automounts from the `systemctl enable` line**

In `scripts/ww-build-image.sh`, change the enable line (currently):

```bash
inchroot 'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client home.automount scratch.automount opt-ohpc-pub.automount; systemctl disable firewalld 2>/dev/null || true'
```

to:

```bash
inchroot 'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client; systemctl disable firewalld 2>/dev/null || true'
```

- [ ] **Step 5: Run the test to verify it passes**

Run: `./scripts/test-ww-build-image.sh`
Expected: `ALL PASS`

- [ ] **Step 6: Commit**

```bash
git add scripts/ww-build-image.sh scripts/test-ww-build-image.sh
git commit -m "fix(scripts): drop image BeeGFS bind units (moved to Warewulf fstab resources)"
```

---

## Task 2: Add ww-set-shared-mounts.sh (BeeGFS binds as profile fstab resources)

**Files:**
- Create: `scripts/ww-set-shared-mounts.sh`
- Create: `scripts/test-ww-set-shared-mounts.sh`

- [ ] **Step 1: Write the failing test**

Create `scripts/test-ww-set-shared-mounts.sh`:

```bash
#!/usr/bin/env bash
#
# test-ww-set-shared-mounts.sh — offline tests for ww-set-shared-mounts.sh.
# Covers: DRY_RUN prints the intended BeeGFS bind resources (and no NFS); a real
# run rewrites a fixture nodes.conf, replacing the stock NFS fstab resources with
# three _netdev automount bind entries. wwctl is stubbed via a PATH shim.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

# --- DRY_RUN: prints intent, touches nothing ---
DRY_RUN=1 "$DIR/ww-set-shared-mounts.sh" > "$TMP/dry.txt" 2>&1 || { echo "FAIL: dry-run exited non-zero"; cat "$TMP/dry.txt"; exit 1; }
DRY="$TMP/dry.txt"
check "dry-run sets /home bind"        'spec=/mnt/beegfs/home file=/home vfstype=none' "$DRY"
check "dry-run sets /scratch bind"     'spec=/mnt/beegfs/scratch file=/scratch vfstype=none' "$DRY"
check "dry-run sets /opt/ohpc/pub bind" 'spec=/mnt/beegfs/opt-ohpc-pub file=/opt/ohpc/pub vfstype=none' "$DRY"
check "dry-run uses _netdev automount beegfs mntops" 'bind,nofail,_netdev,x-systemd\.automount,x-systemd\.requires=beegfs-client\.service' "$DRY"
check "dry-run rebuilds overlay"       'wwctl overlay build' "$DRY"
check_not "dry-run leaves no NFS entry" 'vfstype=nfs|warewulf:' "$DRY"

# --- real run against a fixture nodes.conf, with wwctl stubbed ---
cat > "$TMP/nodes.conf" <<'EOF'
nodeprofiles:
  default:
    comment: This profile is automatically included for each node
    image name: rocky9
    resources:
      fstab:
        - file: /home
          mntops: defaults,nofail
          spec: warewulf:/home
          vfstype: nfs
        - file: /opt
          mntops: defaults,noauto,nofail,ro
          spec: warewulf:/opt
          vfstype: nfs
nodes: {}
EOF
mkdir -p "$TMP/bin"; printf '#!/bin/sh\necho "stub wwctl $*"\n' > "$TMP/bin/wwctl"; chmod +x "$TMP/bin/wwctl"

PATH="$TMP/bin:$PATH" NODESCONF="$TMP/nodes.conf" "$DIR/ww-set-shared-mounts.sh" > "$TMP/real.txt" 2>&1 \
  || { echo "FAIL: real run exited non-zero"; cat "$TMP/real.txt"; exit 1; }

check "real run reports 3 bind entries set" 'resources.fstab to 3 BeeGFS bind entries' "$TMP/real.txt"
# verify the rewritten fixture with python (asserts structure, not just text)
python3 - "$TMP/nodes.conf" <<'PY' && echo "  ok: fixture rewritten correctly" || { echo "  FAIL: fixture rewrite wrong"; fail=1; }
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
fstab = doc["nodeprofiles"]["default"]["resources"]["fstab"]
specs = {e["spec"]: e for e in fstab}
assert set(specs) == {"/mnt/beegfs/home","/mnt/beegfs/scratch","/mnt/beegfs/opt-ohpc-pub"}, specs
files = {e["spec"]: e["file"] for e in fstab}
assert files["/mnt/beegfs/opt-ohpc-pub"] == "/opt/ohpc/pub", files
for e in fstab:
    assert e["vfstype"] == "none", e
    assert e["mntops"] == "bind,nofail,_netdev,x-systemd.automount,x-systemd.requires=beegfs-client.service", e
assert not any(e.get("vfstype") == "nfs" for e in fstab)
PY

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

Make it executable: `chmod +x scripts/test-ww-set-shared-mounts.sh`

- [ ] **Step 2: Run the test to verify it fails**

Run: `./scripts/test-ww-set-shared-mounts.sh`
Expected: FAIL — `ww-set-shared-mounts.sh` does not exist yet (`exited non-zero` / not found).

- [ ] **Step 3: Write the script**

Create `scripts/ww-set-shared-mounts.sh`:

```bash
#!/usr/bin/env bash
#
# ww-set-shared-mounts.sh — point the Warewulf default profile's fstab resources at the
# BeeGFS shared trees (replacing the stock NFS warewulf:/home + warewulf:/opt entries).
# Runs on the head as root. Idempotent: re-running sets the same three entries.
#
# The fstab overlay renders these into each node's /etc/fstab; systemd-fstab-generator
# turns _netdev,x-systemd.automount into cycle-free remote-fs automount units. See spec
# docs/superpowers/specs/2026-06-17-shared-mount-reconciliation-design.md.
#
# Usage (on the head):  ./scripts/ww-set-shared-mounts.sh
# Env: NODESCONF=/etc/warewulf/nodes.conf  PROFILE=default  DRY_RUN=1 (print, don't write)
set -euo pipefail

NODESCONF="${NODESCONF:-/etc/warewulf/nodes.conf}"
PROFILE="${PROFILE:-default}"
MNTOPS="bind,nofail,_netdev,x-systemd.automount,x-systemd.requires=beegfs-client.service"
# spec|file pairs for the three BeeGFS binds (sub-tree under /mnt/beegfs -> mountpoint):
BINDS="/mnt/beegfs/home|/home /mnt/beegfs/scratch|/scratch /mnt/beegfs/opt-ohpc-pub|/opt/ohpc/pub"

if [ "${DRY_RUN:-0}" = "1" ]; then
  echo "would set ${PROFILE} profile resources.fstab in ${NODESCONF} to:"
  for b in $BINDS; do
    echo "  spec=${b%%|*} file=${b##*|} vfstype=none mntops=${MNTOPS}"
  done
  echo "would run: wwctl overlay build"
  exit 0
fi

python3 - "$NODESCONF" "$PROFILE" "$MNTOPS" "$BINDS" <<'PY'
import sys, yaml
path, profile, mntops, binds = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(path) as f:
    doc = yaml.safe_load(f)
prof = doc["nodeprofiles"][profile]
res = prof.setdefault("resources", {})
res["fstab"] = [
    {"spec": b.split("|", 1)[0], "file": b.split("|", 1)[1], "vfstype": "none", "mntops": mntops}
    for b in binds.split()
]
with open(path, "w") as f:
    yaml.safe_dump(doc, f, default_flow_style=False, sort_keys=False)
print(f"set {profile} resources.fstab to {len(res['fstab'])} BeeGFS bind entries")
PY

wwctl overlay build
echo "done. nodes pick up the new fstab on next overlay fetch / reboot." >&2
```

Make it executable: `chmod +x scripts/ww-set-shared-mounts.sh`

- [ ] **Step 4: Run the test to verify it passes**

Run: `./scripts/test-ww-set-shared-mounts.sh`
Expected: `ALL PASS`

- [ ] **Step 5: Commit**

```bash
git add scripts/ww-set-shared-mounts.sh scripts/test-ww-set-shared-mounts.sh
git commit -m "feat(scripts): ww-set-shared-mounts.sh — BeeGFS binds as Warewulf fstab resources"
```

---

## Task 3: Live acceptance on node-9 (requires head access via the cluster SSH key)

**This runs against live hardware** using `/home/diego/.ssh/fiehnlab_cluster_ed25519` (root on the head, `128.120.143.172`). Per policy, no secrets are stored. Commands run on the head from `/root/cluster`.

- [ ] **Step 1: Get the branch onto the head**

The head can't reach GitHub; transfer via a bundle (from the workstation):
```bash
git bundle create /tmp/reconcile.bundle fix/shared-mount-reconciliation
scp -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no /tmp/reconcile.bundle root@128.120.143.172:/root/cluster/
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 \
  'cd /root/cluster && git fetch /root/cluster/reconcile.bundle fix/shared-mount-reconciliation && git checkout fix/shared-mount-reconciliation && git merge --ff-only FETCH_HEAD && git log --oneline -1'
```
Expected: branch tip is the Task 2 commit.

- [ ] **Step 2: Rebuild the image and set the shared-mount resources**

On the head:
```bash
cd /root/cluster
HEAD_IP=192.168.5.31 DNS="192.168.5.1" ./scripts/ww-build-image.sh
./scripts/ww-set-shared-mounts.sh
grep -A14 'resources:' /etc/warewulf/nodes.conf
```
Expected: image rebuilds; the script prints `set default resources.fstab to 3 BeeGFS bind entries`; the `nodes.conf` block now shows the three `/mnt/beegfs/*` bind entries with `vfstype: none` and `mntops: bind,nofail,_netdev,…`, and no `warewulf:` / `nfs` entry.

- [ ] **Step 3: Reprovision and verify node-9 (the cycle gate must now pass)**

On the head:
```bash
./scripts/reprovision-node.sh kvm-node-9
```
Expected: the script runs to completion and ends with `PASS: kvm-node-9 …` — meaning `/localscratch` is mounted, **no systemd ordering cycle**, the automounts are armed, and the node resumed `IDLE`. (Previously this exited at the ordering-cycle gate.)

- [ ] **Step 4: Confirm the cycle is gone and shared automounts are armed**

On the head:
```bash
ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.5.28 '
  journalctl -b --no-pager | grep -i "ordering cycle" || echo "no ordering cycle";
  systemctl --failed --no-legend | grep -v beegfs-client || echo "no unexpected failed units";
  for u in home.automount scratch.automount opt-ohpc-pub.automount; do printf "%s: " "$u"; systemctl is-active "$u"; done;
  findmnt /localscratch -no SOURCE,FSTYPE,SIZE'
```
Expected: `no ordering cycle`; `opt-ohpc-pub.automount` is now `active (waiting)` (it survives — no longer deleted); `/localscratch` still mounted ext4.

- [ ] **Step 5: Record outcome**

Update memory `warewulf-overlay-nfs-overlap.md` to note the reconciliation is done and node-9 is cycle-free.

---

## Notes for the implementer

- Tasks 1 and 2 are offline with self-contained failing→passing test gates; run them in order. Task 3 depends on both.
- Task 3 reuses the existing `scripts/reprovision-node.sh` — its built-in ordering-cycle gate is the acceptance test. If any gate fails, stop and use `superpowers:systematic-debugging`.
- After Task 3 passes, this branch ships via `/gw:merge-it` (the prior round established GitGuardian is advisory and `main` is unprotected — squash-merge keeps history clean).
- Rolling to the other G7 nodes is the same `./scripts/reprovision-node.sh kvm-node-<N>` per node when each is brought into service.
