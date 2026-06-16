# ww-build-image.sh dnf --installroot Rewrite — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `scripts/ww-build-image.sh` actually populate the golden compute image on Warewulf 4.7 by installing via `dnf --installroot` + `chroot` instead of `wwctl … exec` (which masks install failures), fix the slurmd package, and lock the correct interface with a test.

**Architecture:** Packages install from the head's already-configured EPEL/OpenHPC/BeeGFS repos straight into the image rootfs at `/srv/warewulf/chroots/rocky9/rootfs` via `dnf --installroot`; post-install steps (auth, beegfs setup, kmod build, unit enabling) run via `chroot` with `/proc /sys /dev` bind-mounted and torn down before `wwctl image build`. TDD: rewrite the offline `DRY_RUN` test to assert the correct shape (red), then rewrite the script (green), then verify live on the head.

**Tech Stack:** Bash, Warewulf 4.7 (`wwctl image`), dnf `--installroot`, OpenHPC 3 / EL9, BeeGFS client.

**Spec:** `docs/superpowers/specs/2026-06-10-ww-build-image-dnf-installroot-design.md`

---

## File Structure

- `scripts/test-ww-build-image.sh` — offline `DRY_RUN` test; the source of truth for the build interface. Rewritten in Task 1.
- `scripts/ww-build-image.sh` — the build script. Rewritten in Task 2.
- `docs/superpowers/plans/2026-06-04-slurm-cluster-implementation.md` — historical plan with embedded copies of the above; embedded test assertions synced + spec pointer added in Task 3.

---

### Task 1: Rewrite the offline test to lock the correct WW 4.7 interface

**Files:**
- Modify (full rewrite): `scripts/test-ww-build-image.sh`

- [ ] **Step 1: Write the failing test**

Replace the entire contents of `scripts/test-ww-build-image.sh` with:

```bash
#!/usr/bin/env bash
#
# test-ww-build-image.sh — offline tests for ww-build-image.sh (DRY_RUN).
# Locks the WW 4.7 build sequence: import -> dnf --installroot -> configs ->
# chroot post-install -> syncuser -> build. The image must be populated via
# dnf --installroot (NOT wwctl exec, which runs with --build and masks the
# inner command's exit code, so a failed dnf install looks successful).
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

DRY_RUN=1 HEAD_IP=192.168.5.31 DNS="1.2.3.4" "$DIR/ww-build-image.sh" > "$TMP/out.txt" 2>&1 \
  || { echo "FAIL: exited non-zero"; cat "$TMP/out.txt"; exit 1; }
OUT="$TMP/out.txt"

check "imports rocky9 base image"            'wwctl image import .*rockylinux:9 rocky9' "$OUT"
check "installs into rootfs via installroot" 'dnf --installroot=[^ ]*rocky9/rootfs .* install' "$OUT"
check "installs the slurmd daemon"           'slurm-slurmd-ohpc' "$OUT"
check "installs apptainer"                   'apptainer' "$OUT"
check "installs beegfs client"               'beegfs-client' "$OUT"
check "post-install runs inside chroot"      'chroot [^ ]*rocky9/rootfs' "$OUT"
check "creates bind-mount target dirs"       'mkdir -p /home /scratch /opt/ohpc/pub' "$OUT"
check "configless slurmd points at head"     'conf-server 192\.168\.5\.31' "$OUT"
check "chrony points at head"                'server 192\.168\.5\.31 iburst' "$OUT"
check "beegfs kernel module built for image kernel" 'KDIR=/usr/src/kernels' "$OUT"
check "users synced into image"              'wwctl image syncuser --write rocky9' "$OUT"
check "image built last"                     'wwctl image build rocky9' "$OUT"
# regressions we must never reintroduce:
check_not "no submission-only slurm client pkg" 'ohpc-slurm-client' "$OUT"
check_not "image not populated via wwctl exec"  'wwctl (container|image) exec' "$OUT"
# build must come after syncuser
[ "$(grep -n 'syncuser' "$OUT" | head -1 | cut -d: -f1)" -lt \
  "$(grep -n 'image build rocky9' "$OUT" | head -1 | cut -d: -f1)" ] \
  && echo "  ok: syncuser precedes build" || { echo "  FAIL: build before syncuser"; fail=1; }

# HEAD_IP is mandatory
if DRY_RUN=1 DNS=1.2.3.4 HEAD_IP= "$DIR/ww-build-image.sh" >/dev/null 2>&1; then
  echo "  FAIL: missing HEAD_IP did not error"; fail=1
else echo "  ok: missing HEAD_IP errors out"; fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run test to verify it fails (red)**

Run: `bash scripts/test-ww-build-image.sh`
Expected: `FAILURES` — at minimum these fail against the current script:
`installs into rootfs via installroot`, `installs the slurmd daemon`,
`post-install runs inside chroot`, `users synced into image`,
`image built last`, `no submission-only slurm client pkg`,
`image not populated via wwctl exec`.

- [ ] **Step 3: Commit the red test**

```bash
git add scripts/test-ww-build-image.sh
git commit -m "test(ww-build-image): lock WW 4.7 dnf --installroot interface (red)

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 2: Rewrite ww-build-image.sh to pass (green)

**Files:**
- Modify (full rewrite): `scripts/ww-build-image.sh`

- [ ] **Step 1: Write the implementation**

Replace the entire contents of `scripts/ww-build-image.sh` with:

```bash
#!/usr/bin/env bash
#
# ww-build-image.sh — build the single golden compute image (spec §5.6 payoff).
# Runs on the head node as root. Idempotent: re-running re-applies configs and rebuilds.
#
# Warewulf 4.7 (OpenHPC): image rootfs lives at /srv/warewulf/chroots/<name>/rootfs.
# Packages install with `dnf --installroot` from the head (which already has the
# EPEL/OpenHPC/BeeGFS repos) — NOT `wwctl image exec`, which runs with --build and
# masks the inner command's exit code, so a failed `dnf install` looks successful
# and the image is never populated.
#
# Usage:  HEAD_IP=192.168.5.31 DNS="x.x.x.x[ y.y.y.y]" ./scripts/ww-build-image.sh
# Env:    IMAGE=rocky9  DRY_RUN=1 (print instead of execute)
set -euo pipefail

IMAGE="${IMAGE:-rocky9}"
: "${HEAD_IP:?set HEAD_IP (cluster IP of kvm-node-12)}"
: "${DNS:?set DNS (space-separated resolvers, from preflight)}"
CHROOT="/srv/warewulf/chroots/${IMAGE}/rootfs"   # Warewulf 4.7 (OpenHPC) image rootfs path

# On a real run the head must already have these (head Ansible: Task 8 munge, Task 10 connauth)
if [ "${DRY_RUN:-0}" != "1" ]; then
  [ -f /etc/munge/munge.key ]      || { echo "ERROR: /etc/munge/munge.key missing — run head Ansible first" >&2; exit 1; }
  [ -f /etc/beegfs/connauthfile ]  || { echo "ERROR: /etc/beegfs/connauthfile missing — run head Ansible first" >&2; exit 1; }
fi

run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "$@"; else "$@"; fi; }
# write <path-in-chroot> <<EOF ... — in dry-run, echo a marker line with the content
write(){ local p="$1"; local c; c="$(cat)"
  if [ "${DRY_RUN:-0}" = "1" ]; then echo "WRITE ${CHROOT}${p}: ${c}"
  else mkdir -p "$(dirname "${CHROOT}${p}")"; printf '%s\n' "$c" > "${CHROOT}${p}"; fi; }
# inchroot CMD — run a command inside the image via chroot (real exit code, unlike wwctl exec)
inchroot(){ run chroot "$CHROOT" /bin/bash -c "$1"; }

# Bind-mount kernel filesystems so package scriptlets and the kmod build behave.
# Torn down on EXIT and explicitly before the wwctl build (never packed into the image).
unmount_chroot(){ for m in dev/pts dev sys proc; do
  if [ "${DRY_RUN:-0}" = "1" ]; then echo "umount ${CHROOT}/${m}"
  elif mountpoint -q "${CHROOT}/${m}"; then umount "${CHROOT}/${m}" || true; fi; done; }
trap unmount_chroot EXIT
mount_chroot(){ for m in proc sys dev dev/pts; do run mkdir -p "${CHROOT}/${m}"; done
  run mount -t proc  proc     "${CHROOT}/proc"
  run mount -t sysfs sys      "${CHROOT}/sys"
  run mount --bind   /dev     "${CHROOT}/dev"
  run mount --bind   /dev/pts "${CHROOT}/dev/pts"; }

# 1. Base image (populates the rootfs from the OCI image)
run wwctl image import "docker://ghcr.io/warewulf/warewulf-rockylinux:9" "$IMAGE" || true

# 2. Packages installed from the head's repos straight into the rootfs.
#    slurm-slurmd-ohpc = the slurmd daemon (NOT ohpc-slurm-client, submission-only).
#    MPI toolchain (gnu13/openmpi5/ucx) is NOT baked in — it arrives via the shared
#    /opt/ohpc/pub (BeeGFS), same tree the head installs. Lmod in the image reads it.
mount_chroot
run dnf --installroot="$CHROOT" --releasever=9 -y install \
  kernel ohpc-base-compute slurm-slurmd-ohpc munge lmod-ohpc chrony \
  apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make

# 3. Cluster auth + identity
run mkdir -p "${CHROOT}/etc/munge" "${CHROOT}/etc/beegfs"
run cp /etc/munge/munge.key "${CHROOT}/etc/munge/munge.key"
inchroot "chown munge:munge /etc/munge/munge.key && chmod 0400 /etc/munge/munge.key"
run cp /etc/beegfs/connauthfile "${CHROOT}/etc/beegfs/connauthfile"
inchroot "chmod 0400 /etc/beegfs/connauthfile"

# 4. Configless slurmd -> head
write /etc/sysconfig/slurmd <<EOF
SLURMD_OPTIONS="--conf-server ${HEAD_IP}"
EOF

# 5. Time + DNS (static resolv.conf; stop NetworkManager rewriting it)
write /etc/chrony.conf <<EOF
server ${HEAD_IP} iburst
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
EOF
{ for d in $DNS; do echo "nameserver $d"; done; } | write /etc/resolv.conf
write /etc/NetworkManager/conf.d/90-dns-none.conf <<EOF
[main]
dns=none
EOF

# 6. BeeGFS client config + mounts (units tolerate the storage tier being down)
inchroot "/opt/beegfs/sbin/beegfs-setup-client -m $HEAD_IP"
inchroot "sed -i 's|^connAuthFile.*|connAuthFile = /etc/beegfs/connauthfile|' /etc/beegfs/beegfs-client.conf /etc/beegfs/beegfs-helperd.conf"
write /etc/beegfs/beegfs-mounts.conf <<EOF
/mnt/beegfs /etc/beegfs/beegfs-client.conf
EOF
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

# 7. Build beegfs kernel module against the IMAGE kernel (not the head's),
#    then disable on-boot autobuild so nodes never need gcc at runtime.
inchroot '
  KVER=$(rpm -q kernel --qf "%{VERSION}-%{RELEASE}.%{ARCH}\n" | sort -V | tail -1)
  make -j -C /opt/beegfs/src/client/client_module_7/build KDIR=/usr/src/kernels/$KVER || exit 1
  install -D /opt/beegfs/src/client/client_module_7/build/beegfs.ko \
    /lib/modules/$KVER/extra/beegfs.ko
  depmod -a $KVER
  sed -i "s/^buildEnabled.*/buildEnabled=false/" /etc/beegfs/beegfs-client-autobuild.conf || true'

# 8. Services
inchroot 'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client home.mount scratch.mount opt-ohpc-pub.mount; systemctl disable firewalld 2>/dev/null || true'

# 9. Tear down chroot mounts before packing the image.
unmount_chroot

# 10. Users (from head /etc/passwd — created by ansible) then final build
run wwctl image syncuser --write "$IMAGE"
run wwctl image build "$IMAGE"
echo "image '$IMAGE' built. nodes pick it up on next PXE boot." >&2
```

- [ ] **Step 2: Syntax check**

Run: `bash -n scripts/ww-build-image.sh`
Expected: no output, exit 0.

- [ ] **Step 3: Run test to verify it passes (green)**

Run: `bash scripts/test-ww-build-image.sh`
Expected: every line `ok:` and a final `ALL PASS`.

- [ ] **Step 4: Eyeball the dry-run output**

Run: `HEAD_IP=192.168.5.31 DNS="128.120.143.10 128.120.143.11" DRY_RUN=1 ./scripts/ww-build-image.sh`
Expected: a `wwctl image import …` line; one `dnf --installroot=/srv/warewulf/chroots/rocky9/rootfs --releasever=9 -y install … slurm-slurmd-ohpc …` line; `chroot …/rootfs /bin/bash -c …` lines for auth/beegfs/kmod/enable; `WRITE …` config lines; `wwctl image syncuser --write rocky9` then `wwctl image build rocky9`. No `wwctl … exec` and no `ohpc-slurm-client`.

- [ ] **Step 5: Commit the green script**

```bash
git add scripts/ww-build-image.sh
git commit -m "fix(scripts): ww-build-image — install via dnf --installroot, not wwctl exec

wwctl image exec runs with --build (default true), which masks the inner
command's exit code: a failed dnf install returned 0 and left the image
unpopulated. Install packages with dnf --installroot from the head's repos
and run post-install via chroot (real exit codes under set -euo pipefail).
Also: slurm-slurmd-ohpc (the slurmd daemon) replaces ohpc-slurm-client
(submission tools only); canonical wwctl image; /proc,/sys,/dev bind-mounts
for the chroot phase, unmounted before the build.

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 3: Sync the embedded copy in the historical plan doc

**Files:**
- Modify: `docs/superpowers/plans/2026-06-04-slurm-cluster-implementation.md`

The 2026-06-04 plan embeds an old copy of the test assertions (around lines 1419-1428) that now describe the broken interface. Update them so the historical record isn't actively misleading, and point to the new spec.

- [ ] **Step 1: Update the embedded test assertions**

In `docs/superpowers/plans/2026-06-04-slurm-cluster-implementation.md`, replace the embedded check block:

```bash
check "imports rocky9 base image"        'wwctl container import .*rockylinux:9 rocky9' "$OUT"
check "adds OpenHPC release into chroot" 'ohpc-release-3' "$OUT"
check "installs slurm client stack"      'ohpc-slurm-client' "$OUT"
check "installs apptainer"               'apptainer' "$OUT"
check "installs beegfs client"           'beegfs-client' "$OUT"
check "users synced into image"          'wwctl container syncuser --write rocky9' "$OUT"
check "image built last"                 'wwctl container build rocky9' "$OUT"
```

with:

```bash
check "imports rocky9 base image"            'wwctl image import .*rockylinux:9 rocky9' "$OUT"
check "installs into rootfs via installroot" 'dnf --installroot=[^ ]*rocky9/rootfs .* install' "$OUT"
check "installs the slurmd daemon"           'slurm-slurmd-ohpc' "$OUT"
check "installs apptainer"                   'apptainer' "$OUT"
check "installs beegfs client"               'beegfs-client' "$OUT"
check "users synced into image"              'wwctl image syncuser --write rocky9' "$OUT"
check "image built last"                     'wwctl image build rocky9' "$OUT"
```

Also update the two ordering greps in that same embedded block from
`'wwctl container build rocky9'` / `container build rocky9` to `'wwctl image build rocky9'` / `image build rocky9` to match.

- [ ] **Step 2: Add a spec pointer note**

Immediately above that embedded test block, add the line:

```markdown
> **Superseded for WW 4.7:** the real `ww-build-image.sh`/test were reworked to install via `dnf --installroot` + `chroot` (not `wwctl exec`). See `docs/superpowers/specs/2026-06-10-ww-build-image-dnf-installroot-design.md`.
```

- [ ] **Step 3: Commit**

```bash
git add docs/superpowers/plans/2026-06-04-slurm-cluster-implementation.md
git commit -m "docs(plan): sync embedded ww-build-image test to 4.7 dnf --installroot interface

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

### Task 4: Live verification on the head (Part B)

**Not a code change** — manual verification over SSH. Run from the local machine.
Do not proceed to ship until this passes.

- [ ] **Step 1: Confirm SSH + wwctl version on the head**

Run:
```bash
ssh -i ~/.ssh/fiehnlab-cluster_ed25519 root@192.168.5.31 'hostname; wwctl version'
```
Expected: head hostname (kvm-node-12) and Warewulf `4.7.x`.

- [ ] **Step 2: Get the working tree onto the head**

The script must be the rewritten version. From the local repo:
```bash
scp -i ~/.ssh/fiehnlab-cluster_ed25519 scripts/ww-build-image.sh root@192.168.5.31:/root/ww-build-image.sh
```
(Or `git pull` on the head if the repo is checked out there — confirm it's on this branch/commit first.)

- [ ] **Step 3: Dry-run on the head**

Replace `<resolvers>` with the head's real resolvers from preflight (space-separated).
```bash
ssh -i ~/.ssh/fiehnlab-cluster_ed25519 root@192.168.5.31 \
  'DRY_RUN=1 HEAD_IP=192.168.5.31 DNS="<resolvers>" bash /root/ww-build-image.sh'
```
Expected: same command shapes as the local dry-run; correct `/srv/warewulf/chroots/rocky9/rootfs` paths.

- [ ] **Step 4: Confirm the head has the repos dnf --installroot will use**

```bash
ssh -i ~/.ssh/fiehnlab-cluster_ed25519 root@192.168.5.31 \
  'dnf repolist | grep -iE "epel|ohpc|beegfs"'
```
Expected: EPEL, OpenHPC, and BeeGFS repos present and enabled. If any are missing, stop — head Ansible needs to run first (out of scope for this plan).

- [ ] **Step 5: Live run**

```bash
ssh -i ~/.ssh/fiehnlab-cluster_ed25519 root@192.168.5.31 \
  'HEAD_IP=192.168.5.31 DNS="<resolvers>" bash /root/ww-build-image.sh'
```
Expected: completes with `image 'rocky9' built…`. Because the rewrite uses real
exit codes under `set -euo pipefail`, any dnf/chroot failure aborts here (the
old silent-success bug is gone).

- [ ] **Step 6: Capture evidence the image is actually populated**

```bash
ssh -i ~/.ssh/fiehnlab-cluster_ed25519 root@192.168.5.31 '
  rpm --root /srv/warewulf/chroots/rocky9/rootfs -q slurm-slurmd-ohpc munge beegfs-client chrony apptainer
  ls -l /srv/warewulf/chroots/rocky9/rootfs/lib/modules/*/extra/beegfs.ko
  ls -l /srv/warewulf/provision/images/rocky9.img.gz
  mount | grep rocky9/rootfs || echo "no leftover chroot mounts (good)"'
```
Expected: every package reports an installed version (no "not installed"); the
`beegfs.ko` exists; `rocky9.img.gz` exists with a recent timestamp; no leftover
bind mounts under the chroot.

- [ ] **Step 7: Record the verdict**

If all evidence is green, the change is verified end-to-end. If anything fails,
stop and debug (superpowers:systematic-debugging) before shipping — do not merge
a script that hasn't produced a populated image + artifact on the real head.

---

### Task 5: Ship

- [ ] **Step 1: Confirm offline tests + live verification both passed.**
- [ ] **Step 2: Ship via `/gw:merge-it`** (branch is `fix/ww-build-image-warewulf47`): PR → review → merge to `main`.
- [ ] **Step 3: Update the memory note** `warewulf-4.7-image-build.md` — change its closing line from "still needs the `dnf --installroot` rewrite" to record that the rewrite landed (commit/PR ref).

---

## Self-Review

**Spec coverage:** import → ✓T2; drop in-chroot repo bootstrap + OHPC_RPM → ✓T2; dnf --installroot with slurm-slurmd-ohpc → ✓T2; chroot post-install (auth/beegfs/kmod/units) → ✓T2; /proc,/sys,/dev mounts + trap + pre-build unmount → ✓T2; write() unchanged configs → ✓T2; wwctl image syncuser/build ordering → ✓T2/T1; correct-interface test incl. check_not for exec + ohpc-slurm-client → ✓T1; plan-doc sync → ✓T3; live verification (rpm --root, .ko, img.gz, repolist) → ✓T4; ship → ✓T5. No gaps.

**Placeholder scan:** `<resolvers>` in Task 4 is a real runtime value the operator supplies from preflight (explicitly called out), not an unfilled plan placeholder. No TBD/TODO/"handle edge cases" present.

**Type/name consistency:** helper names `run`/`write`/`inchroot`/`mount_chroot`/`unmount_chroot`, var `CHROOT`, image `rocky9`, package `slurm-slurmd-ohpc`, and command `wwctl image …` are used identically across the test (T1), script (T2), and plan-doc sync (T3). Test patterns (`dnf --installroot=[^ ]*rocky9/rootfs`, `chroot [^ ]*rocky9/rootfs`, `wwctl image build rocky9`) match the script's emitted dry-run lines.
