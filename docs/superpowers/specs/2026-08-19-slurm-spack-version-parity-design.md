# Slurm/hive version parity via Spack — design

Status: approved by user, ready for implementation planning.

## Motivation

The Fiehnlab cluster runs Slurm 25.11.4 via OpenHPC's `slurm-ohpc` packages.
UC Davis HPCCF's `hive` cluster runs Slurm 26.05.1, built via Spack. OpenHPC's
repo does not package 26.05.1 (confirmed against live `dnf` repo metadata on
the head, dated 2026-06-08 — 25.11.4 is the newest available).

Driver: **pure version consistency with hive**, not a specific feature, bug
fix, or interop requirement (e.g. no plan to submit jobs across clusters or
federate). Confirmed with the user directly.

Maintenance appetite: the user is willing to maintain version lockstep with
hive **indefinitely** — i.e. this is not a one-time bump, it's adopting a
repeatable process to be re-run whenever hive's Slurm version moves again
(hive tracks upstream SchedMD releases under HPCCF's own Spack builds, which
now use calendar-based versioning, e.g. 25.11 → 26.05 → presumably 26.11+).

## Non-goals

- **Not** federating with or submitting jobs to hive. hive remains a
  separate, unrelated UC Davis HPCCF cluster (see memory:
  `whiteale-is-kvm-node-12`).
- **Not** a full toolchain migration off OpenHPC. OpenMPI (`openmpi5-pmix-gnu13-ohpc`,
  5.0.5) already matches hive's default and is untouched by this work.
  `gnu13-compilers-ohpc`, `pmix-ohpc`, `hwloc-ohpc`, `ucx-ohpc`, `munge`,
  `lmod-ohpc`, MariaDB all stay exactly as OpenHPC provides them.
- **Not** mirroring HPCCF's full Spack environment (the "Approach 2 — full
  mirror" option considered and explicitly rejected — see Approaches below).

## Approaches considered

**Approach 1 — surgical Spack build of Slurm only (chosen).** Spack builds
*only* Slurm, with `pmix`, `munge`, `hwloc`, `ucx`, and a MariaDB client
library declared as `packages.yaml` **external** packages pointing at
OpenHPC's already-installed versions. Smallest blast radius; directly
targets the stated goal without rebuilding anything not asked for.

**Approach 2 — full Spack environment mirroring hive exactly (rejected for
now).** Rebuild the entire toolchain (Slurm, OpenMPI, pmix, munge, ucx, a
compiler) together in one concretized Spack environment, eliminating
ABI-compatibility guesswork entirely by building everything from one
dependency graph — the way HPCCF actually builds hive. Rejected because it
replaces this cluster's whole software-provisioning model (OpenHPC RPMs →
Spack) to solve a problem (ABI mismatch risk) that Approach 1 may not even
have. Revisit only if Approach 1 hits a real, unresolvable external-package
linking wall.

## Architecture

1. **Spack bootstrap on the head.** A local Spack install (e.g. `git clone`
   into `/opt/spack`), independent of CVMFS's spack instance — this cluster
   must be able to build/rebuild without depending on campus HPCCF
   infrastructure being reachable.
2. **`packages.yaml` external declarations** pin `pmix` (`pmix-ohpc`),
   `hwloc` (`hwloc-ohpc`), `ucx` (`ucx-ohpc`), and a MariaDB client library
   (`mariadb-connector-c-devel`) to OpenHPC's installed versions/paths — all
   four confirmed to ship the headers/pkgconfig files Spack needs (verified
   directly on the head, 2026-08-19). **`munge` is the one exception**: no
   `munge-devel` package exists in any enabled repo (OpenHPC, EPEL, or base
   — confirmed empty on all three). Spack builds its own `munge` **client
   library** (not external) purely so Slurm has headers to link against; the
   **running `munged` daemon stays exactly as OpenHPC installed it** — same
   key, same socket, same package, untouched. Slurm's fresh munge client
   talks to that same long-running daemon over munge's socket protocol,
   which is designed to tolerate exactly this kind of cross-build interop.
3. **Versioned install prefix**, e.g. `/opt/spack/opt/.../slurm-<version>-<hash>`,
   with a stable symlink (e.g. `/opt/spack-slurm/current`) that the modulefile
   and systemd units point at — so a version bump only moves the symlink
   forward, it doesn't require touching every consumer's path.
4. **OpenHPC's `slurm-ohpc`/`slurm-slurmctld-ohpc`/`slurm-slurmdbd-ohpc`
   RPMs are uninstalled** on the head — they cannot coexist at the same
   filesystem paths as a hand-built install.
5. **Hand-written systemd units** for `slurmctld` and `slurmdbd`, adapted
   from Slurm's own `contrib/systemd/` templates in the upstream source tree
   (pulled from the Slurm source tarball at build time — not guessed),
   pointing `ExecStart` at the Spack prefix.
6. **Compute nodes: `slurmd` stays baked into the Warewulf image, not
   BeeGFS-shared.** This repo already hit and fixed a boot-ordering bug
   (memory: `slurmd-deps-on-beegfs-opt-ohpc`) where a BeeGFS-dependent
   `slurmd` fails if the mount isn't up yet at boot. A Spack-built `slurmd`
   must follow the same rule: the binary and its runtime shared libs get
   copied into the image rootfs directly during `scripts/ww-build-image.sh`,
   with a matching hand-written `slurmd.service` unit. Munge, `hwloc-libs`,
   and the configless-slurmd-points-at-head config stay as they are today.
7. **The local `slurm` Lmod modulefile** (added in PR #106) stops being a
   documentation-only no-op — it now sets `PATH`/`LD_LIBRARY_PATH`/`MANPATH`
   to the Spack prefix, and its pinned default version tracks whatever's
   currently built.
8. **A repeatable version-bump procedure** — e.g.
   `scripts/spack-rebuild-slurm.sh <version>` — that: bumps a version
   variable, re-concretizes and rebuilds via Spack, moves the `current`
   symlink, updates the modulefile pin, rebuilds the compute image, and
   triggers a rolling reboot (the same sequence used to deploy PR #106).
   **This script is the actual "maintain lockstep indefinitely" deliverable**
   — running it is what "catching up to hive's next version" means
   operationally.

## Validation, cutover, and rollback

This is the highest-risk part of the whole change, since it replaces the
process that owns all job scheduling and accounting for the cluster, on the
only head node that exists (no staging environment).

- **Build validation before touching anything live.** `ldd` on the built
  `slurmctld`/`slurmd`/`slurmdbd` binaries to confirm no unresolved symbols
  against the external `pmix`/`munge`/MariaDB libs, plus a config-parse
  dry-run (`slurmctld -D -f <conf> -N`-style) against the *existing*
  `slurm.conf` — all before stopping the running OpenHPC-packaged daemons.
- **Cutover is a maintenance-window operation, not a rolling no-downtime
  change.** Stop the old `slurmdbd`+`slurmctld`, swap binaries/units, start
  the new ones, verify `sinfo`/`squeue`/`sacctmgr show cluster` come back
  clean. Already-running jobs are unaffected (supervised by `slurmd`,
  independent of controller uptime) — new submissions pause for the window.
- **The real rollback risk is the accounting database, not the binaries.**
  `slurmdbd` auto-upgrades its MariaDB schema on first start against a newer
  Slurm version — a one-way migration. Reverting the `slurmdbd` *binary*
  afterward does not undo an already-upgraded schema. Mitigation: a
  `mysqldump` backup immediately before cutover, and the old OpenHPC
  packages/binaries kept on disk (not purged) until the new stack has run
  clean for a soak period — that dump-plus-binaries pair is the actual
  rollback path, not "reinstall the RPM."
- **Controller and compute nodes can't drift far apart.** Slurm generally
  supports only one version of skew between controller and `slurmd` during a
  rolling upgrade (controller first, workers rolled after). Because this is
  a large version jump (25.11.4 → 26.05.1, not an adjacent bump), the
  controller cutover and the compute-node image rollout need to happen close
  together in time, not stretched across a long window.

## Open verification items

**Resolved during design (2026-08-19), verified directly on the head:**

- `pmix-ohpc`, `hwloc-ohpc`, `ucx-ohpc` all ship headers already — clean
  Spack externals, no `-devel` needed.
- `mariadb-connector-c-devel` is available and installable — clean external.
- `munge-devel` does not exist in any enabled repo (OpenHPC, EPEL, base all
  checked, all empty). Resolution: Spack builds its own `munge` client
  library (not external) purely to link against; the running `munged`
  daemon is untouched (see Architecture #2 above).

**Still open, implementation-time:**

- The exact content of Slurm's `contrib/systemd/` unit templates for the
  target version (must be pulled from the actual Slurm source tarball, not
  guessed, to preserve `Type=notify`/watchdog/restart-policy behavior
  OpenHPC's own units had).
- Confirming Spack's Slurm build accepts the external pmix/hwloc/ucx/mariadb
  versions currently installed without version-constraint conflicts.

## Out of scope for the first implementation pass

- The actual `scripts/spack-rebuild-slurm.sh` version-bump automation is
  designed here conceptually but should be built and proven once, by hand,
  for the *first* version (26.05.1) before being generalized into a
  reusable script — don't build the general tool before the first concrete
  use case has validated the steps it encodes.
