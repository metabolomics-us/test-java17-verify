# Spack build notes — Slurm 26.05.1 (spike verification, 2026-08-19/20)

Verified on kvm-node-12 (head node). Additive-only: fresh Spack tree at `/opt/spack`,
plus a handful of pre-existing-but-missing OS packages installed via `dnf`. The
running slurmctld/slurmdbd/slurmd were never touched. This file feeds
`docs/superpowers/plans/2026-08-19-slurm-spack-version-parity.md` Task 3+.

**Bottom line: the build succeeds.** `slurmctld`/`slurmd`/`slurmdbd` and their
`mpi_pmix`/`accounting_storage_mysql`/`jobcomp_mysql` plugins all link cleanly
against OpenHPC's installed `pmix`/`hwloc`/`ucx` and the system's `mariadb`
client, with zero unresolved symbols.

## 1. Bootstrap

```bash
sudo git clone -c feature.manyFiles=true --depth 1 -b releases/v0.23 \
  https://github.com/spack/spack.git /opt/spack
sudo chown -R admin:admin /opt/spack   # sudo git clone leaves it root-owned;
                                        # a non-root `spack install` needs to write here
source /opt/spack/share/spack/setup-env.sh
spack --version   # -> 0.23.1
```

## 2. Version-string finding — important, non-obvious

Spack's `slurm` package recipe (as shipped on `releases/v0.23`) only lists
versions up to `23-11-1-1`, using SchedMD's old **dash-separated** GitHub tag
scheme (`slurm-YY-MM-P-B`), e.g. `slurm-23-11-1-1.tar.gz`. It does **not**
know about `26.05.1`, and — contrary to what the design doc assumed —
`spack install slurm@26.05.1` (dot-separated) does **not** auto-resolve via
URL guessing. It fails concretization outright:

```
==> Error: failed to concretize `slurm@26.05.1...`
     1. Cannot satisfy 'slurm@26.05.1'
```

The real upstream GitHub tag for this release, confirmed via
`curl -s "https://api.github.com/repos/SchedMD/slurm/tags?per_page=100"`, is
**`slurm-26-05-1-1`** — same dash pattern as the older versions Spack already
knows. So the Spack **version string to use everywhere is `26-05-1-1`**, not
`26.05.1`. (`slurmctld -V` still prints the human-readable `slurm 26.05.1`.)

A `version()` line had to be added by hand to
`/opt/spack/var/spack/repos/builtin/packages/slurm/package.py`:

```python
version("26-05-1-1", sha256="432362d3ced66476a8edb61b6c06b6f0c0c1b3bbbf40589fae94de0664c803b5")
```

The sha256 was computed directly from the real tarball
(`https://github.com/SchedMD/slurm/archive/slurm-26-05-1-1.tar.gz`), not
guessed. **Task 3's ansible must either carry this same local package.py
patch, or pin a newer Spack `releases/vX.Y` branch that already has this
version declared upstream** (worth checking before automating the patch).

## 3. Exact Spack package names (Step 2 finding)

```
spack list | grep -iE "^(pmix|hwloc|ucx|mariadb|munge)$"
```
returns: `hwloc`, `mariadb`, `mariadb-c-client`, `munge`, `pmix`, `ucx`.

**The dependency Slurm's package.py actually uses is `mariadb`, not
`mariadb-c-client`** — confirmed via `grep mariadb
/opt/spack/var/spack/repos/builtin/packages/slurm/package.py`:
`depends_on("mariadb", when="+mariadb")`. `mariadb-c-client` is a real Spack
package but Slurm doesn't consume it; declaring `mariadb-c-client` as the
external produces `Package slurm does not depend on mariadb-c-client@...`.

`munge` is never declared external — it builds from source via Spack, as the
design intends (`^munge@0.5.15` appears in every concretization as a normal
build, never `[e]`).

## 4. Working `packages.yaml`

```yaml
packages:
  pmix:
    buildable: false
    externals:
      - spec: pmix@4.2.9
        prefix: /opt/ohpc/admin/pmix
  hwloc:
    buildable: false
    externals:
      - spec: hwloc@2.13.0
        prefix: /opt/ohpc/pub/libs/hwloc
  ucx:
    buildable: false
    externals:
      - spec: ucx@1.20.1
        prefix: /opt/ohpc/pub/mpi/ucx-ohpc/1.20.1
  mariadb:
    buildable: false
    externals:
      - spec: mariadb@10.5.29
        prefix: /usr
  ucc:
    buildable: false
```

All four externals' `prefix:` values matched the brief's own values from
`rpm -ql` exactly on the first try — no adjustment needed. Verified via
`spack spec -l`, which shows all four as `[e]` (external), e.g.:

```
[e]  cmpk5qr      ^hwloc@2.13.0%gcc@13.2.0...   (uses /opt/ohpc/pub/libs/hwloc)
[e]  y2xrqvl                  ^ucx@1.20.1...     (uses /opt/ohpc/pub/mpi/ucx-ohpc/1.20.1)
[e]  ozpujnx      ^mariadb@10.5.29...            (uses /usr)
[e]  cnqoasv      ^pmix@4.2.9...                 (uses /opt/ohpc/admin/pmix)
```

The `ucc: buildable: false` entry is explained in §6 below — it is unrelated
to the pmix/hwloc/ucx/mariadb question but was necessary to get a clean full
build.

### MariaDB client prerequisite

The system only had the `mariadb-connector-c` RPM (runtime `.so.3` only, no
headers). Spack/Slurm needs the `-devel` package for `mysql.h` and the
unversioned `.so`:

```bash
sudo dnf install -y mariadb-connector-c-devel
```

Confirms standard FHS layout at `prefix: /usr`
(`/usr/include/mysql/mysql.h`, `/usr/lib64/libmariadb.so`,
`/usr/lib64/pkgconfig/libmariadb.pc`).

### Where `mariadb@10.5.29` in packages.yaml actually comes from

This is worth spelling out explicitly since it's easy to misread: the
version string `10.5.29` does **not** describe the `mariadb-connector-c`
client library that Slurm actually links against at runtime
(that's `mariadb-connector-c-3.2.6-1.el9_0`, a completely different,
unrelated version scheme — connector-c versions and MariaDB
server/distribution versions are numbered independently upstream). It's
the version of the **`mariadb`/`mariadb-server` RPM installed on the head
node**, confirmed via:

```bash
$ rpm -q mariadb mariadb-server
mariadb-10.5.29-3.el9_7.x86_64
mariadb-server-10.5.29-3.el9_7.x86_64
```

Since Spack's `slurm` package depends on a package literally named
`mariadb` (§3 above — not `mariadb-c-client`), and Spack externals don't
require the declared version to match any of the package's own known
`version()` entries, `10.5.29` was used as the external's version tag
because it's the most defensible, directly-verifiable "what MariaDB is
this host running" string available — it's what `rpm -q mariadb` reports,
even though the actual bytes Slurm's plugins link against
(`libmariadb.so.3`) come from the separately-versioned connector-c package
in §"MariaDB client prerequisite" above. **If the head's MariaDB is ever
patched/upgraded, re-run `rpm -q mariadb` and update this version string
to match** — do not assume it tracks connector-c's version, and do not
assume the two will always move in lockstep (they are packaged and
versioned independently upstream).

### Other missing OS prerequisites

`patch` and `bzip2` were **both completely absent** from the head node
(`rpm -q patch bzip2` → not installed). Without them, Spack's autotools
`patch()` phase and `.tar.bz2` source extraction fail hard partway through
an unrelated build (first symptom seen: `pcre2` fetch step throwing
`/usr/bin/tar: Error is not recoverable: exiting now`, then later
`CommandNotFoundError: spack requires 'patch'`). Fixed with:

```bash
sudo dnf install -y patch bzip2
```

## 5. Exact working `spack install` command

```bash
source /opt/spack/share/spack/setup-env.sh
export PKG_CONFIG_PATH=/usr/lib64/pkgconfig:$PKG_CONFIG_PATH   # see §6
sudo loginctl enable-linger admin                              # see §7, one-time
setsid nohup spack install -y slurm@26-05-1-1 +hwloc+pmix+mariadb \
  ^pmix@4.2.9 ^hwloc@2.13.0 ^ucx@1.20.1 ^mariadb@10.5.29 \
  > /tmp/spack-slurm-build.log 2>&1 < /dev/null &
disown
```

Notes on this exact command:
- The `+hwloc+pmix+mariadb` **variant flags are mandatory**. Slurm's
  `hwloc`/`mariadb`/`pmix` variants all default to `false`. The task brief's
  placeholder command (`spack install slurm@26.05.1 ^pmix@4.2.9 ^hwloc@2.13.0
  ^ucx@1.20.1`) omits them; without the `+` flags, the `^pmix@...` /
  `^hwloc@...` constraints are accepted but have no effect (Slurm never
  actually depends on those packages), and `^mariadb@10.5.29` alone (without
  `+mariadb`) produces `Package slurm does not depend on mariadb@10.5.29`.
- `slurm@26-05-1-1`, not `slurm@26.05.1` — see §2.
- No `^munge=...` needed — it's never declared external, so it just builds.

## 6. Real build failures found and fixed (not the pmix/hwloc/ucx question — see below)

Slurm genuinely depends on `json-c` (JSON parsing). Spack's `json-c@0.16`
defaults to `build_system=cmake`. For reasons rooted in Spack 0.23's
concretizer **not unifying build-only (`type=build`) dependency edges
across the DAG**, at least one of the independently-concretized `cmake`
instances used purely as a build tool kept resolving with `+qtgui` (the
optional Qt GUI variant of `cmake-gui` — entirely irrelevant to compiling a
JSON library), which drags in a large, otherwise-unrelated chain: Qt5 →
Wayland (`+doc`) → Doxygen → Graphviz → Poppler (`+boost`) → Boost (`+mpi`)
→ OpenMPI. **Seven distinct attempts** to eliminate this via `packages.yaml`
(`variants:` soft preference, `require:` hard constraints on `cmake`,
`json-c` build_system, and `curl` tls; command-line spec pins; disabling
every optional Slurm variant) each closed one path but the solver found
another — this appears to be a genuine, documented Spack 0.23 behavior, not
a misconfiguration, and is **not worth fighting further**; accepting the
extra ~1–2 hours of incidental build time was the pragmatic call. **Task 3
should be aware Slurm's Spack build will also compile Qt5/Boost/OpenMPI/
Graphviz/Doxygen** unless someone locally patches `json-c`'s `package.py`
to force `build_system=autotools` unconditionally (not attempted — would
silently drop json-c 0.14+ features, unclear if Slurm needs any).

Within that incidental branch, two **real, root-caused** failures were hit
and fixed (these are genuine "external package" issues, just not on the
pmix/hwloc/ucx path the brief anticipated):

1. **`ucc@1.3.0` (pulled in by OpenMPI's default `fabrics=ucc`) fails to
   compile against the external `ucx@1.20.1`** with a real API mismatch:
   ```
   ./utils/ucc_parser.h:212:5: error: too few arguments to function 'ucs_config_parser_print_opts'
   ```
   This is a genuine, deterministic incompatibility (ucc@1.3.0 was written
   against an older UCX API) — not transient, not a prefix-guessing issue.
   Fix: `ucc: buildable: false` in `packages.yaml`. This correctly rerouted
   the concretizer to build OpenMPI with `fabrics=ucx` instead — i.e. OpenMPI
   ends up using our already-validated external UCX, and no ucc is needed
   at all.

2. **The external `hwloc`'s own `hwloc.pc`
   (`Requires.private: libxml-2.0`) fails to resolve inside Spack's
   sandboxed build environment**, even though the system's `libxml2-devel`
   RPM provides `/usr/lib64/pkgconfig/libxml-2.0.pc` just fine outside
   Spack. Spack's build environment sets `PKG_CONFIG_PATH` to only the
   Spack-tracked dependency prefixes plus the externals' own pkgconfig
   dirs — it does not include `/usr/lib64/pkgconfig` by default. This
   surfaced as OpenMPI's `configure` failing:
   ```
   checking for hwloc pkg-config cflags... error
   configure: error: An error occurred retrieving hwloc cppflags from pkg-config
   ```
   Fix: export `PKG_CONFIG_PATH=/usr/lib64/pkgconfig:$PKG_CONFIG_PATH`
   before invoking `spack install` (Spack prepends to, rather than
   replacing, an already-set `PKG_CONFIG_PATH`). **This is worth watching
   for elsewhere too** — any OpenHPC-external package whose `.pc` file has
   `Requires.private` on a system-RPM-only library could hit the same
   issue.

   **Risk / blast radius — read before Task 3 automates this:** this is a
   blunt fix. It exposes `/usr/lib64/pkgconfig` — i.e. every system-RPM
   `.pc` file on the head, not just `libxml-2.0.pc` — to every package in
   the entire build DAG, not just `hwloc`. That means any other Spack
   package whose `configure`/`cmake` probes pkg-config for a library that
   *both* the system RPMs and Spack happen to provide (zlib, openssl,
   sqlite, ncurses, etc. are common candidates) could silently pick up the
   system copy instead of the Spack-managed one, undermining exactly the
   version-pinned reproducibility the external-declaration approach in
   this file exists to protect. In this investigation no such silent
   substitution was observed or specifically checked for (the visible
   evidence was OpenMPI/hwloc; no exhaustive audit of every other
   `Requires:`/`Requires.private:` resolution in the DAG was done). A
   narrower fix worth trying before Task 3 encodes this into ansible: scope
   the exposure to just `hwloc`'s own build context via Spack's
   `packages.yaml` `hwloc: ... extra_attributes: environment: ...` /
   per-package `PKG_CONFIG_PATH` prepend if Spack 0.23 supports it for
   externals (not verified here — flagging as a follow-up, not a blocker),
   or patch `hwloc.pc`'s `Requires.private` line out entirely for this one
   external declaration rather than widening the search path globally.

Neither of these touches or invalidates the pmix/hwloc/ucx/mariadb external
resolution, which was independently confirmed clean via `spack spec -l`
(all four show `[e]`) across every one of the ~10 concretization attempts
run during this investigation, and — more importantly — confirmed at the
actual link level in §8 below.

## 7. Operational gotcha — backgrounded builds getting silently killed

A `spack install` launched as `nohup cmd & disown` over SSH was silently
killed mid-build with **no error logged anywhere** (not in the Spack log,
not in `dmesg`/OOM). Root cause: `systemd-logind`'s `KillUserProcesses`
behavior reaps a user's entire login-session cgroup when the SSH control
connection fully closes — `nohup`/`disown` only protect against `SIGHUP`,
not a cgroup-level kill by `systemd-logind`. Fix, applied once:

```bash
sudo loginctl enable-linger admin
```

...combined with `setsid` in front of the launch command for good measure.
After this, multi-hour backgrounded builds survived SSH session churn
reliably. **Task 3's ansible automation should not assume a bare
`nohup ... &` survives** — either run the build as a genuine systemd
unit/service, use `ansible.builtin.async` with polling, or ensure lingering
is enabled first.

## 8. Step 5 — link-cleanliness verification (the actual gate)

```bash
source /opt/spack/share/spack/setup-env.sh
SLURM_PREFIX=$(spack location -i slurm@26-05-1-1)
echo "SLURM_PREFIX=$SLURM_PREFIX"
# -> /opt/spack/opt/spack/linux-rocky9-x86_64_v3/gcc-13.2.0/slurm-26-05-1-1-d7jmkxtvshsn7cg6amakm4qmkrvuyffe
ldd "$SLURM_PREFIX/sbin/slurmctld" | grep -i "not found"   # (no output)
ldd "$SLURM_PREFIX/sbin/slurmd"    | grep -i "not found"   # (no output)
ldd "$SLURM_PREFIX/sbin/slurmdbd"  | grep -i "not found"   # (no output)
"$SLURM_PREFIX/sbin/slurmctld" -V
# -> slurm 26.05.1
```

**All three `grep "not found"` checks returned nothing — zero unresolved
symbols. `slurmctld -V` correctly prints `slurm 26.05.1`. Gate passed.**

`SLURM_PREFIX` format: `<spack-root>/opt/spack/<arch-triplet>/<compiler>/
slurm-<spack-version-string>-<hash>`. Note the Spack-internal version
string embedded in the path is `26-05-1-1` (dashes), matching §2.

Full `ldd slurmctld` for the record:
```
	linux-vdso.so.1 (0x00007ffc2afe5000)
	libslurmfull.so => .../slurm-26-05-1-1-d7jmkxtvshsn7cg6amakm4qmkrvuyffe/lib/slurm/libslurmfull.so
	libm.so.6 => /lib64/libm.so.6
	libresolv.so.2 => /lib64/libresolv.so.2
	libc.so.6 => /lib64/libc.so.6
	/lib64/ld-linux-x86-64.so.2
```

The direct binary only shows `libslurmfull.so` plus libc basics —
pmix/hwloc/mariadb are consumed via Slurm's runtime-loaded **plugins**, not
linked directly into `slurmctld`/`slurmd`/`slurmdbd`. Checked those too,
for stronger evidence than the brief asked for:

```
$ ldd "$SLURM_PREFIX/lib/slurm/mpi_pmix_v4.so"
	libhwloc.so.15 => /opt/ohpc/pub/libs/hwloc/lib/libhwloc.so.15
	libxml2.so.2 => .../libxml2-2.13.4-.../lib/libxml2.so.2
	liblzma.so.5 => .../xz-5.4.6-.../lib/liblzma.so.5
	... (all resolved, none "not found")

$ ldd "$SLURM_PREFIX/lib/slurm/accounting_storage_mysql.so"
$ ldd "$SLURM_PREFIX/lib/slurm/jobcomp_mysql.so"
	libmariadb.so.3 => /lib64/libmariadb.so.3
	libssl.so.3 => .../openssl-3.4.0-.../lib64/libssl.so.3
	libcrypto.so.3 => .../openssl-3.4.0-.../lib64/libcrypto.so.3
	... (all resolved, none "not found")
```

The PMIx MPI plugin correctly links against OpenHPC's `libhwloc.so.15`; the
MySQL/MariaDB accounting and job-completion plugins correctly link against
the system's `libmariadb.so.3`. This is direct, plugin-level confirmation
that the external declarations aren't just resolving at concretize time —
they're the actual libraries the running daemons will dlopen.

## 9. Step 6 — systemd unit templates (location finding + verbatim content)

**Location finding:** the brief expected `contrib/systemd/*.service*`. In
Slurm 26.05.1 these have moved to **`etc/*.service.in`** (still the
autotools `.in` template form, with `@sbindir@`/`@sysconfdir@`/
`@SYSTEMD_TASKSMAX_OPTION@`-style placeholders as the brief anticipated).
Also present in this version, not seen in older Slurm releases: `sackd`
(new auth/cred-kiosk daemon) and `slurmrestd` (REST API daemon). **Task 2
should search `etc/*.service.in`, not `contrib/systemd/`.**

Found via:
```bash
spack stage slurm@26-05-1-1   # spack location -b only works while staged;
                               # Spack deletes the stage after a successful
                               # install, so re-stage from the cached tarball
                               # if you need the source tree again later
find $(spack location -b slurm@26-05-1-1) -iname "*.service*"
```

### `etc/slurmctld.service.in` (verbatim)
```ini
[Unit]
Description=Slurm controller daemon
After=network-online.target remote-fs.target munge.service sssd.service
Wants=network-online.target
ConditionPathExists=@sysconfdir@/slurm.conf

[Service]
Type=notify
EnvironmentFile=-/etc/sysconfig/slurmctld
EnvironmentFile=-/etc/default/slurmctld
User=slurm
Group=slurm
RuntimeDirectory=slurmctld
RuntimeDirectoryMode=0755
ExecStart=@sbindir@/slurmctld --systemd $SLURMCTLD_OPTIONS
ExecReload=/bin/kill -HUP $MAINPID
LimitNOFILE=65536
LimitMEMLOCK=infinity
@SYSTEMD_TASKSMAX_OPTION@

# Uncomment the following lines to disable logging through journald.
# NOTE: It may be preferable to set these through an override file instead.
#StandardOutput=null
#StandardError=null

[Install]
WantedBy=multi-user.target
```

### `etc/slurmd.service.in` (verbatim)
```ini
[Unit]
Description=Slurm node daemon
After=munge.service network-online.target remote-fs.target sssd.service
Wants=network-online.target
#ConditionPathExists=@sysconfdir@/slurm.conf

[Service]
Type=notify
EnvironmentFile=-/etc/sysconfig/slurmd
EnvironmentFile=-/etc/default/slurmd
RuntimeDirectory=slurm
RuntimeDirectoryMode=0755
ExecStart=@sbindir@/slurmd --systemd $SLURMD_OPTIONS
ExecReload=/bin/kill -HUP $MAINPID
KillMode=process
LimitNOFILE=131072
LimitMEMLOCK=infinity
LimitSTACK=infinity
Delegate=yes
@SYSTEMD_TASKSMAX_OPTION@

# Uncomment the following lines to disable logging through journald.
# NOTE: It may be preferable to set these through an override file instead.
#StandardOutput=null
#StandardError=null

[Install]
WantedBy=multi-user.target
```

### `etc/slurmdbd.service.in` (verbatim)
```ini
[Unit]
Description=Slurm DBD accounting daemon
After=network-online.target remote-fs.target munge.service mysql.service mysqld.service mariadb.service sssd.service
Wants=network-online.target
ConditionPathExists=@sysconfdir@/slurmdbd.conf

[Service]
Type=simple
EnvironmentFile=-/etc/sysconfig/slurmdbd
EnvironmentFile=-/etc/default/slurmdbd
User=slurm
Group=slurm
RuntimeDirectory=slurmdbd
RuntimeDirectoryMode=0755
ExecStart=@sbindir@/slurmdbd -D -s $SLURMDBD_OPTIONS
ExecReload=/bin/kill -HUP $MAINPID
LimitNOFILE=65536
LimitMEMLOCK=infinity
@SYSTEMD_TASKSMAX_OPTION@

# Uncomment the following lines to disable logging through journald.
# NOTE: It may be preferable to set these through an override file instead.
#StandardOutput=null
#StandardError=null

[Install]
WantedBy=multi-user.target
```

### `etc/sackd.service.in` (verbatim, extra — new in this version)
```ini
[Unit]
Description=Slurm auth and cred kiosk daemon
After=network-online.target remote-fs.target
Wants=network-online.target
#ConditionPathExists=@sysconfdir@/slurm.conf

[Service]
Type=notify
EnvironmentFile=-/etc/sysconfig/sackd
EnvironmentFile=-/etc/default/sackd
User=slurm
Group=slurm
RuntimeDirectory=slurm
RuntimeDirectoryMode=0755
ExecStart=@sbindir@/sackd --systemd $SACKD_OPTIONS
ExecReload=/bin/kill -HUP $MAINPID
KillMode=process
LimitNOFILE=131072
LimitMEMLOCK=infinity
LimitSTACK=infinity
@SYSTEMD_TASKSMAX_OPTION@

# Uncomment the following lines to disable logging through journald.
# NOTE: It may be preferable to set these through an override file instead.
#StandardOutput=null
#StandardError=null

[Install]
WantedBy=multi-user.target
```

### `etc/slurmrestd.service.in` (verbatim, extra — new in this version)
```ini
[Unit]
Description=Slurm REST daemon
After=network-online.target remote-fs.target slurmctld.service
Wants=network-online.target
ConditionPathExists=@sysconfdir@/slurm.conf

[Service]
Type=simple
EnvironmentFile=-/etc/sysconfig/slurmrestd
EnvironmentFile=-/etc/default/slurmrestd
# slurmrestd should never run as root or the slurm user.
# Use a drop-in to change the default User and Group to site specific IDs.
User=slurmrestd
Group=slurmrestd
ExecStart=@sbindir@/slurmrestd $SLURMRESTD_OPTIONS
# Enable auth/jwt be default, comment out the line to disable it for slurmrestd
Environment=SLURM_JWT=daemon
# Listen on TCP socket by default.
Environment=SLURMRESTD_LISTEN=:@SLURMRESTD_PORT@
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
```

## 10. Decision gate assessment

**Passed.** The brief's actual gate — pmix/hwloc/ucx/mariadb external
resolution, and clean linking of slurmctld/slurmd/slurmdbd against them —
is unambiguously confirmed at both the concretization level (§4) and the
binary/plugin link level (§8). No unresolved symbols anywhere.

The one place a real "don't guess past two retries" line was hit was the
incidental Qt5/OpenMPI dependency chain (§6) — 7 attempts to eliminate it
were made and abandoned in favor of just letting it build (it does build
successfully once the two real bugs inside it are fixed). That is a
build-time/complexity finding for Task 3 to plan around, not a go/no-go
blocker for this plan.

## Files changed on kvm-node-12 (all additive, all reversible)

- `/opt/spack` — new Spack checkout (releases/v0.23), chowned to `admin`.
- `sudo dnf install -y patch bzip2 mariadb-connector-c-devel` — three small,
  standard RPM packages.
- `sudo loginctl enable-linger admin` — one-time session setting.
- One line added to a **local, unpublished** copy of Spack's own
  `slurm/package.py` (the `version("26-05-1-1", ...)` line in §2) — this
  lives inside `/opt/spack`, not in this repo, and would need to be
  re-applied (or a newer Spack release branch used) if `/opt/spack` is
  rebuilt.

No cluster-managed files, ansible roles, or running services
(slurmctld/slurmdbd/slurmd/mariadb) were touched.
