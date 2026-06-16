# ww-build-image.sh — WW 4.7 `dnf --installroot` rewrite

- **Date:** 2026-06-10
- **Branch:** `fix/ww-build-image-warewulf47`
- **Status:** Approved design
- **Related:** spec §5.6 (golden compute image); memory note `warewulf-4.7-image-build.md`

## Problem

`scripts/ww-build-image.sh` populates the golden compute image by running
`wwctl container exec <image> /bin/bash -c "dnf -y install …"`. On the head's
**Warewulf 4.7.0** (OpenHPC build) this **silently fails to install anything**:
`wwctl image exec` runs with `--build` (default true), and the *build's* exit
status (0) masks the inner command's real exit code — a failed `dnf install`
looks successful. The image is therefore never populated, yet the script exits 0.

Two further defects:

1. **Wrong package:** the script installs `ohpc-slurm-client` (submission tools
   only). A compute node needs `slurm-slurmd-ohpc` — the actual `slurmd` daemon.
2. The on-disk test `scripts/test-ww-build-image.sh` asserts the *broken*
   interface (it greps for `wwctl container exec … dnf` and `ohpc-slurm-client`),
   so it cannot catch the failure.

The current branch's 4 commits fixed only path and exec-syntax issues, not the
fundamental "exec silently swallows install failures" problem.

## Goal

Rewrite the build so the image is **actually populated**, with the daemon
package corrected, the canonical `wwctl image` command name, and a test that
locks the correct interface. Then verify live on the head.

## Approach

Install packages with `dnf --installroot` driven from the head (which already
has EPEL/OpenHPC/BeeGFS repos configured). Run post-install steps via `chroot`.
These return real exit codes, so `set -euo pipefail` aborts on any failure.

### Unchanged (already correct)

- `run()` / `DRY_RUN` wrapper.
- `write()` helper — writes config files directly into `$CHROOT` (no exec; this
  always worked): `/etc/sysconfig/slurmd`, `/etc/chrony.conf`,
  `/etc/resolv.conf`, `/etc/NetworkManager/conf.d/90-dns-none.conf`,
  `/etc/beegfs/beegfs-mounts.conf`, and the three `.mount` units.
- `CHROOT=/srv/warewulf/chroots/${IMAGE}/rootfs`.
- Preflight guards for `/etc/munge/munge.key` and `/etc/beegfs/connauthfile`
  (skipped under `DRY_RUN`).
- `HEAD_IP` / `DNS` mandatory env vars.

### Changed

1. **Command name:** all `wwctl container …` → `wwctl image …`
   (import, syncuser, build). `container` is a deprecated 4.7 alias; use canonical.
2. **Drop in-chroot repo bootstrap:** remove the `wwctl … exec … ohpc-release`
   install and the `cp …/beegfs.repo` into the chroot. `dnf --installroot`
   resolves from the head's repos. Remove the now-unused `OHPC_RPM` env var.
3. **Package install** becomes a single host-side command:
   ```
   dnf --installroot="$CHROOT" --releasever=9 -y install \
     kernel ohpc-base-compute slurm-slurmd-ohpc munge lmod-ohpc chrony \
     apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make
   ```
   `slurm-slurmd-ohpc` **replaces** `ohpc-slurm-client`.
4. **Post-install via `chroot`** (real exit codes, `pipefail` aborts on failure):
   - munge.key/connauthfile: `cp` into chroot (host-side), then
     `chroot "$CHROOT" /bin/bash -c "chown munge:munge … && chmod 0400 …"`.
   - `beegfs-setup-client -m $HEAD_IP` + connAuthFile `sed`.
   - `mkdir -p /home /scratch /opt/ohpc/pub` (bind-mount targets).
   - beegfs kernel module: build against the **image** kernel
     (`KDIR=/usr/src/kernels/$KVER`), `install` the `.ko`, `depmod -a $KVER`,
     set `buildEnabled=false`.
   - `systemctl enable` the service + `.mount` units; `systemctl disable firewalld`.
5. **chroot mount management:** bind-mount `/proc /sys /dev` (and `/dev/pts`)
   into `$CHROOT` before the chroot phase; an `EXIT` trap unmounts them
   (guarded, idempotent). Explicitly unmount **before** `wwctl image build` so
   the mounts are never packed into the image.
6. **Final steps:** `wwctl image syncuser --write "$IMAGE"` then
   `wwctl image build "$IMAGE"` (syncuser must precede build).

## Components / data flow

```
head repos (EPEL/OpenHPC/BeeGFS)         head /etc/{munge,beegfs}
        │                                         │
   dnf --installroot ──► $CHROOT ◄── cp + write() ─┘
        │                    │
        │              chroot post-install (auth, beegfs, kmod, enable units)
        │                    │
        └──► wwctl image syncuser ──► wwctl image build ──► rocky9.img.gz
```

`$CHROOT = /srv/warewulf/chroots/rocky9/rootfs`
artifact = `/srv/warewulf/provision/images/rocky9.img.gz`

## Error handling

- `set -euo pipefail` — any `dnf`/`chroot` non-zero aborts the run (the whole
  point of moving off `wwctl exec`).
- Preflight asserts munge.key + connauthfile exist (live runs only).
- chroot mounts cleaned up via `trap … EXIT` even on failure; unmount is guarded
  (`|| true`) so it is safe under `DRY_RUN` (where nothing was mounted) and on
  double-unmount.
- `wwctl image import … || true` tolerates a re-import of an existing image
  (idempotent re-runs).

## Testing

### Offline (TDD, `scripts/test-ww-build-image.sh`)

Rewrite to assert the **correct** interface, then drive the rewrite red→green.
Mirror the same edits into the plan doc's embedded copy
(`docs/superpowers/plans/2026-06-04-slurm-cluster-implementation.md`).

Assertions (all against `DRY_RUN=1` output):
- imports base image: `wwctl image import .*rockylinux:9 rocky9`
- installs via installroot: `dnf --installroot=\S*rocky9/rootfs .* install`
- installs the slurmd daemon: `slurm-slurmd-ohpc`
- does **not** install the client-only pkg: `ohpc-slurm-client` **absent** (`check_not`)
- no exec-based population remains: `wwctl (container|image) exec` **absent** (`check_not`)
- installs apptainer / beegfs-client (under the dnf line)
- configless slurmd points at head: `conf-server 192\.168\.5\.31`
- chrony points at head: `server 192\.168\.5\.31 iburst`
- post-install via chroot: `chroot \S*rocky9/rootfs`
- beegfs module built for image kernel: `KDIR=/usr/src/kernels`
- bind-mount targets created: `mkdir -p /home /scratch /opt/ohpc/pub`
- users synced: `wwctl image syncuser --write rocky9`
- image built last: `wwctl image build rocky9`, and syncuser precedes build
- `HEAD_IP` mandatory (empty → non-zero exit)

Plus `bash -n` syntax check.

### Live (head node, part B)

```
ssh -i ~/.ssh/fiehnlab-cluster_ed25519 root@192.168.5.31
```

1. `DRY_RUN=1 HEAD_IP=192.168.5.31 DNS="<resolvers>" ./scripts/ww-build-image.sh`
   — confirm command shapes and paths.
2. Live run (no `DRY_RUN`).
3. Evidence to capture:
   - `rpm --root /srv/warewulf/chroots/rocky9/rootfs -q slurm-slurmd-ohpc munge beegfs-client`
   - beegfs `.ko` present: `ls /srv/warewulf/chroots/rocky9/rootfs/lib/modules/*/extra/beegfs.ko`
   - build artifact: `ls -l /srv/warewulf/provision/images/rocky9.img.gz`
   - no leftover bind mounts under the chroot (`mount | grep rocky9/rootfs` empty).

## Out of scope

- Node registration (`ww-register-nodes.sh`), profiles, PXE boot of real nodes.
- MPI toolchain (arrives via shared `/opt/ohpc/pub` over BeeGFS, not baked in).
- Any change to head Ansible repo setup (assumed already correct).

## Ship

After offline tests pass and live verification confirms a populated image +
artifact, ship via `/gw:merge-it` (PR → review → merge to `main`).
