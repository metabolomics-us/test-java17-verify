# Slurm/hive Version Parity via Spack Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the Slurm version gap with hive (25.11.4 → 26.05.1) by building Slurm from source via Spack, replacing OpenHPC's packaged `slurmctld`/`slurmdbd`/`slurmd`, while leaving OpenMPI/munge/compilers/pmix/hwloc/ucx exactly as OpenHPC installed them.

**Architecture:** Spack builds only Slurm, external-packaging `pmix-ohpc`/`hwloc-ohpc`/`ucx-ohpc`/`mariadb-connector-c-devel` against what's already installed, and building its own `munge` client library (no `-devel` package exists to make munge a clean external — verified directly on the head) that links to the same untouched running `munged`. The build-and-stage phase is safe to run any time (additive, doesn't touch live services); the actual swap is a separate, explicitly-gated playbook run only with human go-ahead during a maintenance window.

**Tech Stack:** Ansible (existing `head` role), Spack, Slurm 26.05.1, systemd, bash test scripts (`scripts/test-*.sh`, matching this repo's existing check/check_not convention).

**Spec:** `docs/superpowers/specs/2026-08-19-slurm-spack-version-parity-design.md`

## Global Constraints

- OpenMPI (`openmpi5-pmix-gnu13-ohpc`), `gnu13-compilers-ohpc`, `pmix-ohpc`, `hwloc-ohpc`, `ucx-ohpc`, `munge`, `lmod-ohpc`, MariaDB stay exactly as OpenHPC provides them — nothing in this plan touches those packages.
- `slurmd` on compute nodes must stay baked into the Warewulf image, never BeeGFS-shared (memory: `slurmd-deps-on-beegfs-opt-ohpc` — a boot-ordering bug this repo already hit once).
- The actual cutover (stopping the live `slurmctld`/`slurmdbd`, uninstalling OpenHPC's Slurm packages) requires `-e confirm=yes` on the playbook invocation and is never run as part of a normal `site.yml` converge.
- `mysqldump` backup of `slurm_acct_db` happens immediately before cutover — non-negotiable, since `slurmdbd`'s schema auto-upgrade on first start against a newer Slurm is one-way.
- Controller cutover and the compute-node image rollout happen close together in time (not stretched across a long window) — Slurm only tolerates one version of controller/worker skew during a rolling upgrade.
- Every new/modified ansible task or script gets an offline test in `scripts/test-*.sh`, following the existing `check`/`check_not` grep-based pattern (see `scripts/test-head-modules-precedence.sh`, `scripts/test-ww-build-image.sh` for reference) — run via `bash scripts/test-all.sh` before every commit.
- Branch per task, never commit to `main` directly, PR + merge per task once its tests pass.

---

### Task 1: Verify the Spack build is actually feasible (spike — no live changes)

This task has no traditional red/green test cycle — it's a research spike whose deliverable is a documented, reproducible command sequence proving Spack can build Slurm 26.05.1 against this head's installed `pmix-ohpc`/`hwloc-ohpc`/`ucx-ohpc`/MariaDB, with its own `munge`, before anything in later tasks assumes it works.

**Files:**
- Create: `docs/runbooks/slurm-spack-build-notes.md` (the findings artifact — exact commands that worked, exact package names Spack uses, any version-constraint surprises)

**Interfaces:**
- Produces: the exact `spack install` command line and `packages.yaml` content that Task 3 will encode into ansible. Task 3 cannot start until this file exists and its build succeeded.

- [ ] **Step 1: SSH to the head and bootstrap a throwaway Spack install**

```bash
ssh kvm-node-12 '
  sudo git clone -c feature.manyFiles=true --depth 1 -b releases/v0.23 \
    https://github.com/spack/spack.git /opt/spack
  source /opt/spack/share/spack/setup-env.sh
  spack --version
'
```

Expected: prints a Spack version string (e.g. `0.23.x`). If the clone fails on
network access, stop here and report — Spack needs GitHub reachability from
the head (already confirmed reachable via `curl -sI https://github.com`
returning HTTP/2 200 during design verification).

- [ ] **Step 2: Confirm Slurm 26.05.1 and the exact Spack package names for pmix/hwloc/ucx/mariadb are available**

```bash
ssh kvm-node-12 '
  source /opt/spack/share/spack/setup-env.sh
  spack list slurm
  spack info slurm | grep -A20 "Preferred version\|Safe versions\|Versions:"
  spack list | grep -iE "^(pmix|hwloc|ucx|mariadb|munge)$"
'
```

Expected: `slurm` appears in the list, and either `26.05.1` is a known version
or close enough that `spack install slurm@26.05.1` will fetch it directly from
the URL Spack's `slurm` package recipe constructs (Spack's Slurm package
tracks upstream tags, so an exact point release not yet in Spack's own
`versions()` list can usually still be added via `spack install
slurm@26.05.1` — Spack will attempt the URL pattern and either succeed or
report a checksum/fetch error, which tells us definitively). Record the exact
package names printed (do not assume `mariadb-c-client` or similar without
seeing it in this output).

- [ ] **Step 3: Write a scratch `packages.yaml` declaring the OpenHPC-installed externals**

```bash
ssh kvm-node-12 '
  mkdir -p ~/.spack
  cat > ~/.spack/packages.yaml <<YAML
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
YAML
'
```

Note: the exact `prefix:` paths above come from the `rpm -ql` output already
captured during design verification (2026-08-19). If `spack info pmix` (etc.)
reports different expected internal layout (e.g. it expects `lib64/`
directly under prefix but OpenHPC's package uses a different subdir), Spack's
external detection will fail at Step 5 with a clear "could not find library"
error — adjust the `prefix:` to point at whichever directory actually
contains the `.so`/`.pc` files (find via `find /opt/ohpc -iname
"libpmix.so*"` etc.) and retry. Do not guess past two retries — if it's not
resolving cleanly, stop and report the exact error rather than trying
increasingly creative prefix overrides.

For the MariaDB client, use whatever exact Spack package name Step 2's
`spack list` output showed (commonly `mariadb-c-client` or `mariadb`,
confirm before writing) with `prefix: /usr` (RPM-installed, standard FHS
layout) added to the same `packages.yaml`.

- [ ] **Step 4: Attempt the build**

```bash
ssh kvm-node-12 '
  source /opt/spack/share/spack/setup-env.sh
  spack install slurm@26.05.1 ^pmix@4.2.9 ^hwloc@2.13.0 ^ucx@1.20.1 \
    2>&1 | tee /tmp/spack-slurm-build.log
'
```

(Adjust the `^mariadb-...@...` constraint into this command once Step 2/3
confirm the exact package+version name — this placeholder command omits it
deliberately since guessing the wrong spec here would just produce a
confusing concretization error; the real command used gets recorded verbatim
in the findings file in Step 6.)

Expected: eventually either `==> slurm@26.05.1 : Successfully installed` or a
concretization/build error. If it fails, read the error — common failure
modes are (a) a version constraint conflict between Spack's default `munge`
dependency and something already on the system (resolve by NOT declaring
munge external at all, letting Spack build its own per the design — if
Spack's `slurm` recipe doesn't take munge as a variant/dependency by
default, check `spack info slurm | grep -i munge` for the exact variant
flag, e.g. `+munge`), or (b) a missing header at link time (re-check the
external `prefix:` as in Step 3's note).

- [ ] **Step 5: Verify the resulting binaries link cleanly**

```bash
ssh kvm-node-12 '
  source /opt/spack/share/spack/setup-env.sh
  SLURM_PREFIX=$(spack location -i slurm@26.05.1)
  echo "SLURM_PREFIX=$SLURM_PREFIX"
  ldd "$SLURM_PREFIX/sbin/slurmctld" | grep -i "not found"
  ldd "$SLURM_PREFIX/sbin/slurmd" | grep -i "not found"
  ldd "$SLURM_PREFIX/sbin/slurmdbd" | grep -i "not found"
  "$SLURM_PREFIX/sbin/slurmctld" -V
'
```

Expected: the three `grep "not found"` commands print nothing (no unresolved
symbols), and `slurmctld -V` prints `slurm 26.05.1`. This is the gate — if
any binary has unresolved symbols, do not proceed to Task 2; go back to Step
3/4 and fix the external package declarations first.

- [ ] **Step 6: Locate the systemd unit templates in the fetched source and record findings**

```bash
ssh kvm-node-12 '
  source /opt/spack/share/spack/setup-env.sh
  SLURM_STAGE=$(spack location -b slurm@26.05.1)
  find "$SLURM_STAGE" -path "*/contrib/systemd/*.service*"
'
```

Expected: paths to `slurmctld.service`, `slurmdbd.service`, `slurmd.service`
(and possibly `.in` template variants with `@sbindir@`-style placeholders —
note which form was found). Copy their exact content into
`docs/runbooks/slurm-spack-build-notes.md` verbatim (this is the source
Task 2 will template from — do not paraphrase or reconstruct from memory).

- [ ] **Step 7: Write the findings file and commit**

Write `docs/runbooks/slurm-spack-build-notes.md` containing: the exact
`packages.yaml` content that worked, the exact `spack install` command line
(with the real mariadb package name/version filled in), the `SLURM_PREFIX`
path format, and the verbatim systemd unit file contents found in Step 6.

```bash
git checkout -b spike/slurm-spack-build-verification
git add docs/runbooks/slurm-spack-build-notes.md
git commit -m "docs: record verified Spack build procedure for Slurm 26.05.1

Spike findings from building Slurm 26.05.1 via Spack against OpenHPC's
existing pmix/hwloc/ucx/mariadb-client, verified on kvm-node-12. Feeds
docs/superpowers/plans/2026-08-19-slurm-spack-version-parity.md Task 3+."
git push -u origin spike/slurm-spack-build-verification
gh pr create --base main --title "docs: verified Spack build procedure for Slurm 26.05.1" --body "Spike findings — no functional changes, no live services touched."
```

**Decision gate:** if Step 4/5 cannot be made to pass after reasonable
troubleshooting (per Step 4's "don't guess past two retries" note), stop
here and report back rather than proceeding to Task 2 — this would mean
Approach 1 (surgical external-package build) has hit the "real,
unresolvable external-package linking wall" the spec's Approach 2 fallback
was written for, and that's a design-level decision, not an
implementation-level one.

---

### Task 2: Ansible templates for the systemd units, sourced from the verified upstream content

**Files:**
- Create: `ansible/roles/head/templates/slurmctld.service.j2`
- Create: `ansible/roles/head/templates/slurmdbd.service.j2`
- Test: `scripts/test-slurm-spack-role.sh` (new)

**Interfaces:**
- Consumes: verbatim systemd unit content recorded in
  `docs/runbooks/slurm-spack-build-notes.md` (Task 1, Step 6/7).
- Produces: two Jinja templates that Task 4's cutover playbook renders to
  `/etc/systemd/system/slurmctld.service` and `/etc/systemd/system/slurmdbd.service`.
  Both templates expose exactly one Jinja variable: `slurm_spack_prefix`
  (an absolute path string, e.g. `/opt/spack/opt/spack/linux-.../slurm-26.05.1-<hash>`).

- [ ] **Step 1: Write the failing test**

```bash
cat > scripts/test-slurm-spack-role.sh <<'EOF'
#!/usr/bin/env bash
# test-slurm-spack-role.sh — offline checks on the Slurm/Spack ansible templates.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTLD="$ROOT/ansible/roles/head/templates/slurmctld.service.j2"
DBD="$ROOT/ansible/roles/head/templates/slurmdbd.service.j2"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

[ -f "$CTLD" ] || { echo "FAIL: $CTLD missing"; exit 1; }
[ -f "$DBD" ]  || { echo "FAIL: $DBD missing"; exit 1; }

check "slurmctld unit ExecStart uses the Spack prefix variable" \
  'ExecStart=\{\{ slurm_spack_prefix \}\}/sbin/slurmctld' "$CTLD"
check "slurmctld unit is Type=notify (matches upstream)" '^Type=notify' "$CTLD"
check "slurmdbd unit ExecStart uses the Spack prefix variable" \
  'ExecStart=\{\{ slurm_spack_prefix \}\}/sbin/slurmdbd' "$DBD"
check "slurmdbd unit is Type=notify (matches upstream)" '^Type=notify' "$DBD"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
EOF
chmod +x scripts/test-slurm-spack-role.sh
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bash scripts/test-slurm-spack-role.sh`
Expected: `FAIL: .../slurmctld.service.j2 missing` (or similar — the template
files don't exist yet).

- [ ] **Step 3: Write the templates, adapted from the verbatim content recorded in Task 1**

Open `docs/runbooks/slurm-spack-build-notes.md`, take the exact
`slurmctld.service` content it recorded, and write it to
`ansible/roles/head/templates/slurmctld.service.j2` with **only** the
`ExecStart=` path (and `PIDFile=`/`EnvironmentFile=` paths if present in the
upstream unit) rewritten to use `{{ slurm_spack_prefix }}` in place of
whatever hardcoded prefix the upstream unit shipped with (typically
`/usr/sbin/` or `@sbindir@`). Do not otherwise change `Type=`, `Restart=`,
`TasksMax=`, `LimitMEMLOCK=`, or any other directive — those preserve the
behavior OpenHPC's own unit had, which is the entire point of sourcing from
upstream instead of hand-authoring. Repeat identically for
`slurmdbd.service.j2` using the recorded `slurmdbd.service` content.

- [ ] **Step 4: Run the test again to verify it passes**

Run: `bash scripts/test-slurm-spack-role.sh`
Expected: `ALL PASS`

- [ ] **Step 5: Commit**

```bash
git checkout -b feat/slurm-spack-systemd-units
git add ansible/roles/head/templates/slurmctld.service.j2 \
        ansible/roles/head/templates/slurmdbd.service.j2 \
        scripts/test-slurm-spack-role.sh
git commit -m "feat(ansible): systemd unit templates for Spack-built Slurm

Sourced verbatim from Slurm 26.05.1's own contrib/systemd/ templates
(see docs/runbooks/slurm-spack-build-notes.md), only the binary path
retargeted to the Spack install prefix. Not yet wired into any
playbook -- see Task 4."
git push -u origin feat/slurm-spack-systemd-units
gh pr create --base main --title "feat(ansible): systemd unit templates for Spack-built Slurm"
```

---

### Task 3: Stage the Spack build via ansible (safe, additive, no live service changes)

This task's ansible runs unconditionally as part of the normal `head` role
converge (`ansible-playbook site.yml --tags head`), same as everything else
in `roles/head/tasks/`. It only ever builds into a new Spack prefix and never
touches the currently-running OpenHPC `slurmctld`/`slurmdbd`/`slurmd` — safe
to run any time, including today, well before any cutover decision.

**Files:**
- Create: `ansible/roles/head/tasks/slurm-spack-stage.yml`
- Modify: `ansible/roles/head/tasks/main.yml` (add the new import)
- Modify: `ansible/group_vars/all/main.yml` (add `slurm_spack_version`)
- Test: `scripts/test-slurm-spack-role.sh` (extend)

**Interfaces:**
- Consumes: the exact `packages.yaml` content and `spack install` command
  verified in Task 1 (from `docs/runbooks/slurm-spack-build-notes.md`).
- Produces: a built Slurm 26.05.1 at a Spack-managed prefix on disk,
  discoverable via `spack location -i slurm@{{ slurm_spack_version }}` —
  this is what Task 4's cutover playbook consumes.

- [ ] **Step 1: Write the failing test additions**

Append to `scripts/test-slurm-spack-role.sh` (before the final pass/fail
line):

```bash
STAGE="$ROOT/ansible/roles/head/tasks/slurm-spack-stage.yml"
[ -f "$STAGE" ] || { echo "FAIL: $STAGE missing"; exit 1; }
check "clones Spack" 'git clone.*spack/spack\.git' "$STAGE"
check "declares pmix as external (not buildable)" 'pmix:' "$STAGE"
check "declares hwloc as external (not buildable)" 'hwloc:' "$STAGE"
check "declares ucx as external (not buildable)" 'ucx:' "$STAGE"
check "does NOT declare munge as external (Spack builds its own)" \
  'munge' "$STAGE" && { echo "  FAIL: munge should not be pinned external — Spack builds its own per design"; fail=1; } || true
check "installs slurm at the pinned version" \
  'spack install slurm@\{\{ slurm_spack_version \}\}' "$STAGE"
check "main.yml imports the new stage task" \
  'import_tasks: slurm-spack-stage.yml' "$ROOT/ansible/roles/head/tasks/main.yml"
check "group_vars pins the target Slurm version" \
  'slurm_spack_version:' "$ROOT/ansible/group_vars/all/main.yml"
```

Note: the `munge` check above is deliberately inverted (a `check` that's
expected to find nothing, wired with `&&`/`||` instead of using `check_not`
directly, to keep the diff-friendly grep-per-line style already established
in the file). Reviewer note when re-reading this step: read the double
negative carefully — it must FAIL the test if `munge:` appears as a
`packages.yaml` external key.

- [ ] **Step 2: Run it to verify it fails**

Run: `bash scripts/test-slurm-spack-role.sh`
Expected: `FAIL: .../slurm-spack-stage.yml missing`

- [ ] **Step 3: Write `ansible/roles/head/tasks/slurm-spack-stage.yml`**

```yaml
---
# Stages a Spack-built Slurm ({{ slurm_spack_version }}) alongside the
# currently-running OpenHPC-packaged Slurm. Safe to run any time: this task
# file only ever builds into a NEW Spack-managed prefix and never touches
# the live slurmctld/slurmdbd/slurmd. See docs/superpowers/specs/
# 2026-08-19-slurm-spack-version-parity-design.md and
# docs/runbooks/slurm-spack-build-notes.md (verified build procedure).
#
# pmix/hwloc/ucx/mariadb are pinned as Spack externals against OpenHPC's
# already-installed builds (all four confirmed to ship headers/pkgconfig).
# munge is the one exception: no munge-devel package exists anywhere on
# this system (verified against OpenHPC, EPEL, and base repos) -- Spack
# builds its own munge client library here purely to link Slurm against;
# the running `munged` daemon stays exactly as OpenHPC installed it.
- name: Spack checkout
  ansible.builtin.git:
    repo: https://github.com/spack/spack.git
    dest: /opt/spack
    version: releases/v0.23
    depth: 1

- name: Spack external-package pins (pmix/hwloc/ucx/mariadb against OpenHPC's installs)
  ansible.builtin.copy:
    content: |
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
    dest: /root/.spack/packages.yaml
    owner: root
    group: root
    mode: "0644"

- name: Build Slurm {{ slurm_spack_version }} via Spack (external pmix/hwloc/ucx; own munge)
  ansible.builtin.shell: |
    source /opt/spack/share/spack/setup-env.sh
    spack install slurm@{{ slurm_spack_version }} ^pmix@4.2.9 ^hwloc@2.13.0 ^ucx@1.20.1
  args:
    creates: "{{ slurm_spack_marker_file | default('/opt/spack/.slurm-' + slurm_spack_version + '-installed') }}"
  register: slurm_spack_build

- name: Mark this version's build complete (creates: guard for idempotent re-runs)
  ansible.builtin.file:
    path: "/opt/spack/.slurm-{{ slurm_spack_version }}-installed"
    state: touch
    mode: "0644"
  when: slurm_spack_build is changed
```

Note on the `creates:` guard: `spack install` is already internally
idempotent (a second run with the same spec is a fast no-op), but the
`shell` module has no native way to express that to Ansible's `changed_when`
without parsing output, so a marker file gives a cheap, correct
`changed`/`ok` signal for reporting purposes without re-invoking Spack's
(slow) concretizer every run once it's built. **Fill in the real MariaDB
`^`-constraint** in the `spack install` line above using the exact package
name/version recorded in `docs/runbooks/slurm-spack-build-notes.md` from
Task 1 — do not leave it as `pmix`/`hwloc`/`ucx`-only if the findings file
recorded a MariaDB constraint was needed to concretize cleanly.

- [ ] **Step 4: Add the version var to group_vars**

Edit `ansible/group_vars/all/main.yml`, adding near the other Slurm-adjacent
vars (after `beegfs_target_offline_timeout_secs` is fine, or grouped near
the top with `cluster_name`):

```yaml
# Slurm/hive version parity (see docs/superpowers/specs/
# 2026-08-19-slurm-spack-version-parity-design.md). Bumping this and
# re-running site.yml --tags head stages the new build (safe, additive);
# it does NOT cut over the live controller -- that's a separate, explicitly
# -e confirm=yes gated playbook (ansible/playbooks/cutover-slurm-spack.yml).
slurm_spack_version: "26.05.1"
```

- [ ] **Step 5: Wire the new task file into `ansible/roles/head/tasks/main.yml`**

Add `- name: Slurm-spack stage` / `ansible.builtin.import_tasks:
slurm-spack-stage.yml` to the existing list in
`ansible/roles/head/tasks/main.yml`, placed directly after the existing
`- name: Slurm` / `import_tasks: slurm.yml` entry (same ordering rationale:
staging the new build has no dependency on anything later in the role, and
keeping it adjacent to `slurm.yml` in the file makes the relationship
obvious to a future reader).

- [ ] **Step 6: Run the test again to verify it passes**

Run: `bash scripts/test-slurm-spack-role.sh`
Expected: `ALL PASS`

- [ ] **Step 7: Syntax-check and run the full offline suite**

```bash
cd ansible && ansible-playbook site.yml --syntax-check && cd ..
bash scripts/test-all.sh
```

Expected: syntax-check passes; `test-all.sh` shows no new failures beyond
the two pre-existing, unrelated ones already documented (`test-ww-build-image.sh`
syncuser check, `test-lifecycle-playbooks.sh` add-storage phase).

- [ ] **Step 8: Commit**

```bash
git checkout -b feat/slurm-spack-stage-build
git add ansible/roles/head/tasks/slurm-spack-stage.yml \
        ansible/roles/head/tasks/main.yml \
        ansible/group_vars/all/main.yml \
        scripts/test-slurm-spack-role.sh
git commit -m "feat(ansible): stage a Spack-built Slurm alongside OpenHPC's

Additive only -- builds Slurm 26.05.1 into a new Spack prefix, external
-packaging pmix/hwloc/ucx/mariadb against OpenHPC's existing installs
and building Spack's own munge client lib (no munge-devel package
exists anywhere on this system, verified). Never touches the live
slurmctld/slurmdbd/slurmd. Safe to run via the normal site.yml
converge starting now, well before any cutover decision."
git push -u origin feat/slurm-spack-stage-build
gh pr create --base main --title "feat(ansible): stage a Spack-built Slurm alongside OpenHPC's"
```

- [ ] **Step 9: Apply to the live head and confirm the build actually completes end-to-end via ansible (not just the manual spike)**

This step touches the live head, but only additively (matches Task 1's spike,
now driven by ansible instead of by hand) — confirm before running:

```bash
ssh kvm-node-12 'cd /root/cluster && sudo git fetch origin && sudo git checkout main && sudo git merge --ff-only origin/main'
ssh kvm-node-12 'sudo bash -c "cd /root/cluster/ansible && ansible-playbook site.yml --tags head"'
```

Expected: the play recap shows `slurm-spack-stage.yml`'s tasks as `changed`
on first run (or `ok` if Task 1's manual spike already built this exact
version — in which case the `creates:` guard makes this a no-op, which is
correct). Verify with `ssh kvm-node-12 'source /opt/spack/share/spack/setup-env.sh; spack find slurm'`.

---

### Task 4: The cutover playbook (explicitly gated — requires human go-ahead to execute, not to plan)

**This task produces the playbook. Do not run it against the live head as
part of implementing this task** — running it is a separate, later decision
that needs its own explicit go-ahead at execution time, during a
maintenance window, per the spec's cutover/rollback section. Writing and
testing the playbook's *content* (syntax-check, dry-run against a scratch
config) is in scope for this task; executing a real cutover is not.

**Files:**
- Create: `ansible/playbooks/cutover-slurm-spack.yml`
- Test: `scripts/test-slurm-spack-role.sh` (extend)

**Interfaces:**
- Consumes: `slurm_spack_version` (group_vars), the Spack-built prefix from
  Task 3 (discovered via `spack location -i slurm@{{ slurm_spack_version }}`
  inside the playbook itself, not hardcoded), the two systemd templates from
  Task 2.
- Produces: nothing later tasks depend on programmatically — this is a
  leaf, manually-invoked operational playbook, same category as
  `ansible/playbooks/reprovision.yml` or `add-compute.yml`.

- [ ] **Step 1: Write the failing test additions**

Append to `scripts/test-slurm-spack-role.sh`:

```bash
CUTOVER="$ROOT/ansible/playbooks/cutover-slurm-spack.yml"
[ -f "$CUTOVER" ] || { echo "FAIL: $CUTOVER missing"; exit 1; }
check "requires explicit confirmation" \
  "confirm | default\('') == 'yes'" "$CUTOVER"
check "backs up the accounting DB before touching anything" \
  'mysqldump' "$CUTOVER"
check "stops the old slurmdbd/slurmctld before removing packages" \
  'state: stopped' "$CUTOVER"
check "removes the OpenHPC slurm packages (not the whole ohpc-base stack)" \
  'ohpc-slurm-server' "$CUTOVER"
check_not "does not remove openmpi (must stay OpenHPC-managed)" \
  'name:.*openmpi5-pmix-gnu13-ohpc\s*$.*state:\s*absent' "$CUTOVER"
check "renders the slurmctld systemd template" \
  'slurmctld\.service\.j2' "$CUTOVER"
check "renders the slurmdbd systemd template" \
  'slurmdbd\.service\.j2' "$CUTOVER"
check "verifies sinfo comes back clean after cutover" 'sinfo' "$CUTOVER"
check "verifies sacctmgr comes back clean after cutover" 'sacctmgr' "$CUTOVER"
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bash scripts/test-slurm-spack-role.sh`
Expected: `FAIL: .../cutover-slurm-spack.yml missing`

- [ ] **Step 3: Write `ansible/playbooks/cutover-slurm-spack.yml`**

```yaml
---
# cutover-slurm-spack.yml — swap the live head from OpenHPC-packaged Slurm to
# the Spack-built {{ slurm_spack_version }} staged by
# roles/head/tasks/slurm-spack-stage.yml. DESTRUCTIVE: stops slurmdbd/
# slurmctld, uninstalls the OpenHPC slurm packages, installs new systemd
# units. Already-running jobs are unaffected (supervised by slurmd,
# independent of controller uptime) -- new submissions pause for the
# duration of this play.
#   ansible-playbook playbooks/cutover-slurm-spack.yml -e confirm=yes
#
# ROLLBACK: this play's mysqldump backup (Step 2 below) is the rollback
# path. slurmdbd auto-upgrades its MariaDB schema on first start against a
# newer Slurm -- that's one-way. Reverting the slurmdbd BINARY after this
# play has started slurmdbd against the new schema will NOT work; restore
# the dump instead. The old OpenHPC slurm-*-ohpc RPMs are NOT purged from
# dnf's cache by this play, so `dnf install slurm-ohpc-25.11.4-...` remains
# possible as part of a full rollback alongside the DB restore.
- name: Cutover to Spack-built Slurm (DESTRUCTIVE)
  hosts: head
  gather_facts: false
  tasks:
    - name: Require explicit confirmation
      ansible.builtin.assert:
        that: (confirm | default('')) == 'yes'
        fail_msg: "Refusing destructive cutover. Re-run with -e confirm=yes."
        quiet: true

    - name: Locate the Spack-built Slurm prefix
      ansible.builtin.shell: |
        source /opt/spack/share/spack/setup-env.sh
        spack location -i slurm@{{ slurm_spack_version }}
      register: slurm_spack_prefix_lookup
      changed_when: false

    - name: Set slurm_spack_prefix fact
      ansible.builtin.set_fact:
        slurm_spack_prefix: "{{ slurm_spack_prefix_lookup.stdout | trim }}"

    - name: Fail early if the staged build isn't actually there
      ansible.builtin.assert:
        that: slurm_spack_prefix is match('^/opt/spack/.+')
        fail_msg: >-
          No staged Slurm {{ slurm_spack_version }} build found. Run
          `ansible-playbook site.yml --tags head` first (stages the build
          safely) before attempting cutover.

    - name: Backup the accounting database before touching anything
      ansible.builtin.shell: >
        mysqldump --single-transaction slurm_acct_db
        > /root/slurm_acct_db-pre-cutover-{{ slurm_spack_version }}.sql
      args:
        creates: "/root/slurm_acct_db-pre-cutover-{{ slurm_spack_version }}.sql"

    - name: Stop the running OpenHPC-packaged Slurm daemons
      ansible.builtin.systemd:
        name: "{{ item }}"
        state: stopped
      loop: [slurmctld, slurmdbd]

    - name: Remove the OpenHPC Slurm packages (leaves ohpc-base/lmod-ohpc/gnu13/openmpi5 untouched)
      ansible.builtin.dnf:
        name:
          - ohpc-slurm-server
          - slurm-devel-ohpc
          - slurm-example-configs-ohpc
          - slurm-perlapi-ohpc
        state: absent

    - name: Install the new slurmctld systemd unit (Spack prefix)
      ansible.builtin.template:
        src: slurmctld.service.j2
        dest: /etc/systemd/system/slurmctld.service
        mode: "0644"

    - name: Install the new slurmdbd systemd unit (Spack prefix)
      ansible.builtin.template:
        src: slurmdbd.service.j2
        dest: /etc/systemd/system/slurmdbd.service
        mode: "0644"

    - name: Reload systemd unit files
      ansible.builtin.systemd:
        daemon_reload: true

    - name: Rewrite the local slurm modulefile to point at the Spack prefix
      ansible.builtin.copy:
        content: |
          #%Module1.0
          proc ModulesHelp { } {
            puts stderr "Local Slurm {{ slurm_spack_version }} (fiehnlab cluster, Spack build)."
            puts stderr "Matches hive's Slurm version. Sets PATH/LD_LIBRARY_PATH to the"
            puts stderr "Spack-built prefix; the fiehnlab controller talks this protocol."
          }
          module-whatis "Local Slurm {{ slurm_spack_version }} (fiehnlab cluster controller, Spack build)"
          prepend-path PATH            "{{ slurm_spack_prefix }}/bin"
          prepend-path PATH            "{{ slurm_spack_prefix }}/sbin"
          prepend-path LD_LIBRARY_PATH "{{ slurm_spack_prefix }}/lib"
          prepend-path MANPATH         "{{ slurm_spack_prefix }}/share/man"
        dest: "/opt/ohpc/pub/modulefiles/slurm/{{ slurm_spack_version }}"
        owner: root
        group: root
        mode: "0644"

    - name: Pin the new version as the Lmod default
      ansible.builtin.copy:
        content: |
          #%Module1.0
          set ModulesVersion "{{ slurm_spack_version }}"
        dest: /opt/ohpc/pub/modulefiles/slurm/.version
        owner: root
        group: root
        mode: "0644"

    - name: Start the new slurmdbd then slurmctld
      ansible.builtin.systemd:
        name: "{{ item }}"
        state: started
      loop: [slurmdbd, slurmctld]

    - name: Wait for slurmctld to accept connections
      ansible.builtin.command: scontrol ping
      register: scontrol_ping
      until: scontrol_ping.rc == 0
      retries: 12
      delay: 5
      changed_when: false

    - name: Verify sinfo reports the cluster cleanly
      ansible.builtin.command: sinfo -h
      register: cutover_sinfo
      changed_when: false
      failed_when: cutover_sinfo.rc != 0

    - name: Verify sacctmgr still sees the cluster's accounting
      ansible.builtin.command: "sacctmgr show cluster {{ cluster_name }} -n"
      register: cutover_sacctmgr
      changed_when: false
      failed_when: cutover_sacctmgr.rc != 0 or cluster_name not in cutover_sacctmgr.stdout

    - name: Report the running version
      ansible.builtin.command: squeue --version
      register: cutover_version
      changed_when: false

    - name: Print cutover summary
      ansible.builtin.debug:
        msg: >-
          Cutover complete: {{ cutover_version.stdout }} running.
          Pre-cutover DB backup at
          /root/slurm_acct_db-pre-cutover-{{ slurm_spack_version }}.sql.
          Next: roll out the matching slurmd to compute nodes (see Task 5) —
          do this promptly, Slurm only tolerates one version of controller
          /worker skew during a rolling upgrade.
```

- [ ] **Step 4: Run the test again to verify it passes**

Run: `bash scripts/test-slurm-spack-role.sh`
Expected: `ALL PASS`

- [ ] **Step 5: Syntax-check (this alone is safe — does not execute the play)**

```bash
cd ansible && ansible-playbook playbooks/cutover-slurm-spack.yml --syntax-check && cd ..
```

Expected: `playbook: playbooks/cutover-slurm-spack.yml`, no errors. Do **not**
run this playbook for real yet (no `-e confirm=yes`, no `--check` against
production either — even `--check` mode would still attempt the
`mysqldump`/`spack location` shell commands since they're not natively
check-mode-aware; reviewing the rendered content is the appropriate
validation at this stage, not a live dry-run).

- [ ] **Step 6: Commit**

```bash
git checkout -b feat/slurm-spack-cutover-playbook
git add ansible/playbooks/cutover-slurm-spack.yml scripts/test-slurm-spack-role.sh
git commit -m "feat(ansible): cutover playbook for Spack-built Slurm (gated, not yet run)

Explicitly requires -e confirm=yes. Stops the live slurmdbd/slurmctld,
removes only the OpenHPC slurm-*-ohpc packages (leaves ohpc-base/
lmod-ohpc/gnu13-compilers-ohpc/openmpi5-pmix-gnu13-ohpc untouched),
installs the new systemd units, rewrites the local slurm modulefile to
point at the Spack prefix, starts the new daemons, verifies sinfo/
sacctmgr. mysqldump backup happens first (schema auto-upgrade is
one-way). NOT executed as part of this commit -- running it against
the live head is a separate maintenance-window decision."
git push -u origin feat/slurm-spack-cutover-playbook
gh pr create --base main --title "feat(ansible): cutover playbook for Spack-built Slurm (gated, not yet run)"
```

**STOP HERE.** Do not proceed to actually running this playbook against the
live head as part of executing this plan. Report back once Tasks 1-4 (and 5-7
below) are merged, and get explicit go-ahead before the maintenance-window
cutover itself.

---

### Task 5: Compute-node `slurmd` — bake the Spack build into the Warewulf image

**Files:**
- Modify: `scripts/ww-build-image.sh`
- Modify: `scripts/test-ww-build-image.sh`

**Interfaces:**
- Consumes: the Spack-built `slurmd` binary + its runtime shared libs from
  the head's Spack prefix (same one Task 3 stages, Task 4's cutover points
  the controller at).
- Produces: an image rootfs with `slurmd` baked in directly (not
  BeeGFS-shared), matching the constraint every other image-baked binary in
  this script already follows.

- [ ] **Step 1: Write the failing test additions**

Append to `scripts/test-ww-build-image.sh` (before the final pass/fail line):

```bash
check_not "no longer installs slurm-slurmd-ohpc from dnf" \
  'dnf --installroot=[^ ]*rocky9/rootfs .*slurm-slurmd-ohpc' "$OUT"
check "copies the Spack-built slurmd binary into the image" \
  'cp .*/sbin/slurmd.*rootfs/usr/sbin/slurmd' "$OUT"
check "copies the Spack-built slurmd's shared libs into the image" \
  'cp .*slurm_spack_prefix.*lib.*rootfs' "$OUT"
check "writes a slurmd systemd unit pointing at /usr/sbin/slurmd" \
  'ExecStart=/usr/sbin/slurmd' "$OUT"
check "still enables slurmd at boot" 'systemctl enable .*slurmd' "$OUT"
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bash scripts/test-ww-build-image.sh`
Expected: new checks fail (`dnf ... slurm-slurmd-ohpc` is still present in
the current script, so `check_not` fails; the `cp`/unit checks fail as
missing).

- [ ] **Step 3: Modify `scripts/ww-build-image.sh`**

Remove `slurm-slurmd-ohpc` from the package list on the line currently
reading:

```bash
run dnf --installroot="$CHROOT" --setopt=reposdir=/etc/yum.repos.d --releasever=9 -y install \
  kernel ohpc-base-compute slurm-slurmd-ohpc hwloc-libs munge lmod-ohpc chrony \
  apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make ignition \
  vim-enhanced cvmfs
```

becomes (drop `slurm-slurmd-ohpc`, everything else unchanged):

```bash
run dnf --installroot="$CHROOT" --setopt=reposdir=/etc/yum.repos.d --releasever=9 -y install \
  kernel ohpc-base-compute hwloc-libs munge lmod-ohpc chrony \
  apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make ignition \
  vim-enhanced cvmfs
```

Then, immediately after the existing "3. Cluster auth + identity" block
(the munge key / beegfs connauthfile copy section), add a new numbered
section copying the Spack-built `slurmd` and its shared libs in, and writing
its systemd unit:

```bash
# 3b. Spack-built slurmd (26.05.1, matches hive -- see docs/superpowers/specs/
#     2026-08-19-slurm-spack-version-parity-design.md). Baked directly into
#     the image, same as every other binary here -- NOT BeeGFS-shared, for
#     the same boot-ordering reason documented in memory
#     slurmd-deps-on-beegfs-opt-ohpc.md (a BeeGFS-dependent slurmd fails if
#     the mount isn't up yet at boot).
: "${SLURM_SPACK_PREFIX:?set SLURM_SPACK_PREFIX (output of: source /opt/spack/share/spack/setup-env.sh; spack location -i slurm@26.05.1)}"
run mkdir -p "${CHROOT}/usr/sbin" "${CHROOT}/usr/lib64/slurm-spack"
run cp "${SLURM_SPACK_PREFIX}/sbin/slurmd" "${CHROOT}/usr/sbin/slurmd"
run cp -r "${SLURM_SPACK_PREFIX}/lib/." "${CHROOT}/usr/lib64/slurm-spack/"
write /etc/ld.so.conf.d/slurm-spack.conf <<EOF
/usr/lib64/slurm-spack
EOF
inchroot "ldconfig"

write /etc/systemd/system/slurmd.service <<EOF
[Unit]
Description=Slurm node daemon
After=network-online.target munge.service
Wants=network-online.target
ConditionPathExists=/etc/slurm/slurm.conf

[Service]
Type=notify
EnvironmentFile=-/etc/sysconfig/slurmd
ExecStart=/usr/sbin/slurmd -D \$SLURMD_OPTIONS
KillMode=process
LimitNOFILE=131072
LimitMEMLOCK=infinity
LimitSTACK=infinity
Delegate=yes
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
```

Note: `SLURM_SPACK_PREFIX` is a required environment variable for this
script now (matching the existing `HEAD_IP`/`DNS` required-var pattern at
the top of the file) — whoever invokes `ww-build-image.sh` (currently the
`warewulf_image` ansible role) must resolve it first via the same
`spack location -i slurm@{{ slurm_spack_version }}` lookup Task 4's cutover
playbook uses. Wire this through `ansible/roles/warewulf_image/tasks/main.yml`
(the task that currently passes `HEAD_IP`/`DNS` as environment to the
script) by adding an equivalent `set_fact`/lookup step there and passing it
through the same way.

- [ ] **Step 4: Run the test again to verify it passes**

Run: `bash scripts/test-ww-build-image.sh`
Expected: `ALL PASS` (aside from the pre-existing unrelated `syncuser`
failure already documented in Global Constraints — confirm it's the *same*
pre-existing failure, not a new one, by diffing against a run on `main`).

- [ ] **Step 5: Update `ansible/roles/warewulf_image/tasks/main.yml`** to resolve and pass `SLURM_SPACK_PREFIX`

Find the existing task that invokes `ww-build-image.sh` (passes `HEAD_IP`/
`DNS` as environment) and add a preceding task:

```yaml
- name: Locate the Spack-built Slurm prefix for the compute image
  ansible.builtin.shell: |
    source /opt/spack/share/spack/setup-env.sh
    spack location -i slurm@{{ slurm_spack_version }}
  register: image_slurm_spack_prefix
  changed_when: false
```

then add `SLURM_SPACK_PREFIX: "{{ image_slurm_spack_prefix.stdout | trim }}"`
to that existing task's `environment:` block, alongside `HEAD_IP`/`DNS`.

- [ ] **Step 6: Commit**

```bash
git checkout -b feat/slurm-spack-compute-image
git add scripts/ww-build-image.sh scripts/test-ww-build-image.sh \
        ansible/roles/warewulf_image/tasks/main.yml
git commit -m "feat(image): bake the Spack-built slurmd into the compute image

Drops slurm-slurmd-ohpc from the image package list; copies the
Spack-built slurmd binary + shared libs in directly (not BeeGFS-shared,
same boot-ordering constraint as everything else baked into this
image -- see memory slurmd-deps-on-beegfs-opt-ohpc.md). New slurmd.
service unit. Rebuilding the image with this change should happen in
the same maintenance window as the controller cutover (Task 4) --
Slurm only tolerates one version of controller/worker skew."
git push -u origin feat/slurm-spack-compute-image
gh pr create --base main --title "feat(image): bake the Spack-built slurmd into the compute image"
```

**Do not rebuild the live image or reboot compute nodes as part of this
task** — that rollout is sequenced with the cutover (Task 7), after Task 4's
playbook has actually run.

---

### Task 6: Formalize the rolling-reboot script (currently only exists ad-hoc)

The rolling compute-node reboot used to deploy PR #106 was written directly
on the head's `/tmp` and never checked into the repo. It's now a recurring
operational need (every future hive version bump repeats this same
sequence) — formalize it now, ahead of needing it for Task 7's rollout.

**Files:**
- Create: `scripts/rolling-reboot-compute.sh`
- Create: `scripts/test-rolling-reboot-compute.sh`

**Interfaces:**
- Produces: a script invoked as `./scripts/rolling-reboot-compute.sh` (no
  required args — reads the compute node list the same way
  `bootstrap/power-compute.sh` does) that Task 7 and every future
  `scripts/spack-rebuild-slurm.sh` invocation (Task 8) call directly.

- [ ] **Step 1: Write the failing test**

```bash
cat > scripts/test-rolling-reboot-compute.sh <<'EOF'
#!/usr/bin/env bash
# test-rolling-reboot-compute.sh — offline checks on rolling-reboot-compute.sh.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/rolling-reboot-compute.sh"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT missing"; exit 1; }
[ -x "$SCRIPT" ] || { echo "FAIL: $SCRIPT not executable"; fail=1; }
check "defaults to the standard 8-node compute list" \
  'NODES="\$\{NODES:-1 3 4 5 6 7 8 9\}"' "$SCRIPT"
check "reboots via systemctl over ssh, one node at a time" \
  'ssh .* "\$node" .*systemctl reboot' "$SCRIPT"
check "waits for the node to leave idle before declaring it down" \
  'while.*idle' "$SCRIPT"
check "waits for the node to return to idle with a bounded timeout" \
  'WAIT_UP' "$SCRIPT"
check "reports a node that never came back rather than hanging forever" \
  'did NOT return to idle' "$SCRIPT"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
EOF
chmod +x scripts/test-rolling-reboot-compute.sh
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bash scripts/test-rolling-reboot-compute.sh`
Expected: `FAIL: .../rolling-reboot-compute.sh missing`

- [ ] **Step 3: Write `scripts/rolling-reboot-compute.sh`**

```bash
#!/usr/bin/env bash
#
# rolling-reboot-compute.sh — reboot compute nodes one at a time, waiting for
# each to leave and return to `idle` in Slurm before moving to the next.
# Run FROM THE HEAD (needs direct root SSH to each compute node, which the
# head has via /root/.ssh/cluster). Used any time a compute-image rebuild
# needs to reach running nodes (e.g. after scripts/ww-build-image.sh changes)
# -- most recently for PR #106's CVMFS/slurm module-shadowing fix, and again
# for the Spack Slurm cutover (docs/superpowers/specs/
# 2026-08-19-slurm-spack-version-parity-design.md).
#
# Usage (on the head): ./scripts/rolling-reboot-compute.sh
# Env: NODES="1 3 4 5 6 7 8 9"  WAIT_DOWN=150  WAIT_UP=600
set -uo pipefail

NODES="${NODES:-1 3 4 5 6 7 8 9}"
WAIT_DOWN="${WAIT_DOWN:-150}"
WAIT_UP="${WAIT_UP:-600}"

for n in $NODES; do
  node="kvm-node-$n"
  echo "=== $node: current state ==="
  sinfo -h -n "$node" -o "%T"

  echo "=== $node: rebooting ==="
  ssh -o ConnectTimeout=8 -o BatchMode=yes "$node" "systemctl reboot" \
    || echo "WARN: reboot command failed for $node"

  echo "=== $node: waiting for it to leave idle/drop ==="
  elapsed=0
  while [ "$elapsed" -lt "$WAIT_DOWN" ]; do
    st=$(sinfo -h -n "$node" -o "%T" 2>/dev/null | head -1)
    [ "$st" != "idle" ] && break
    sleep 5; elapsed=$((elapsed + 5))
  done

  echo "=== $node: waiting for it to return to idle (up to ${WAIT_UP}s) ==="
  ok=0; elapsed=0
  while [ "$elapsed" -lt "$WAIT_UP" ]; do
    st=$(sinfo -h -n "$node" -o "%T" 2>/dev/null | head -1)
    if [ "$st" = "idle" ]; then ok=1; break; fi
    sleep 5; elapsed=$((elapsed + 5))
  done

  if [ "$ok" = "1" ]; then
    bt=$(ssh -o ConnectTimeout=8 -o BatchMode=yes "$node" "uptime -s" 2>/dev/null)
    echo "=== $node: back to idle, boot time: $bt ==="
  else
    echo "!!! $node: did NOT return to idle within ${WAIT_UP}s, state=$st !!!"
  fi
done
echo "=== ROLLING REBOOT COMPLETE ==="
```

- [ ] **Step 4: Run the test again to verify it passes**

Run: `bash scripts/test-rolling-reboot-compute.sh`
Expected: `ALL PASS`

- [ ] **Step 5: Commit**

```bash
git checkout -b feat/rolling-reboot-compute-script
git add scripts/rolling-reboot-compute.sh scripts/test-rolling-reboot-compute.sh
git commit -m "feat(scripts): formalize the rolling compute-node reboot script

Previously only existed ad-hoc (written directly on the head's /tmp to
deploy PR #106). Now a checked-in, tested tool -- needed again for the
Spack Slurm compute rollout (Task 7) and every future hive-version
bump via scripts/spack-rebuild-slurm.sh (Task 8)."
git push -u origin feat/rolling-reboot-compute-script
gh pr create --base main --title "feat(scripts): formalize the rolling compute-node reboot script"
```

---

### Task 7: Execute the cutover and compute rollout (requires live human go-ahead — not run as part of implementing this plan)

**This task is a runbook, not code to write.** Its steps get executed only
after Tasks 1-6 are merged and a maintenance window has been explicitly
agreed with the user. If you are an agent executing this plan
task-by-task, stop after Task 6 and report back — do not run any of the
following without a fresh, explicit go-ahead for *this specific action*,
matching how PR #106's live deployment in this same project required
separate confirmation at each live-changing step.

**Files:** none (operational runbook only)

- [ ] **Step 1 (requires go-ahead): Run the cutover playbook**

```bash
ssh kvm-node-12 'sudo bash -c "cd /root/cluster/ansible && ansible-playbook playbooks/cutover-slurm-spack.yml -e confirm=yes"'
```

Expected: play recap `failed=0`; the final "Print cutover summary" task
shows `slurm 26.05.1` (or whatever `slurm_spack_version` is currently set
to) as the running version.

- [ ] **Step 2 (requires go-ahead): Rebuild the compute image**

```bash
ssh kvm-node-12 'sudo bash -c "cd /root/cluster/ansible && ansible-playbook site.yml --tags image"'
```

Expected: `warewulf_image` role's "Build the golden compute image" task
reports `changed`; verify the new image's rootfs actually has the Spack
`slurmd` (not the OpenHPC one) via:

```bash
ssh kvm-node-12 'sudo file /srv/warewulf/chroots/rocky9/rootfs/usr/sbin/slurmd'
```

- [ ] **Step 3 (requires go-ahead): Roll the compute nodes**

Confirm no jobs are running first (`squeue` should be empty, or at least
confirm with the user which nodes are safe to cycle):

```bash
ssh kvm-node-12 'squeue'
ssh kvm-node-12 './scripts/rolling-reboot-compute.sh'
```

Expected: `ROLLING REBOOT COMPLETE`, every node reported "back to idle" with
a fresh boot time, none reported as failing to return.

- [ ] **Step 4: Final verification**

```bash
ssh kvm-node-12 '
  sinfo -N -o "%N %T"
  squeue --version
  scontrol show config | grep -i slurmversion
'
```

Expected: all compute nodes `idle`, and the controller/client versions match
`slurm_spack_version` cluster-wide.

---

### Task 8: Generalize into a repeatable version-bump script (only after Task 7 has been proven once, by hand)

Per the spec's explicit sequencing: build and prove the manual sequence
first for this one version, *then* extract it into a reusable script — don't
build the general tool before the first concrete use case has validated the
steps it encodes.

**Files:**
- Create: `scripts/spack-rebuild-slurm.sh`
- Create: `scripts/test-spack-rebuild-slurm.sh`

**Interfaces:**
- Consumes: the exact sequence proven in Tasks 3/4/7 (Spack build →
  cutover playbook → image rebuild → rolling reboot).
- Produces: `./scripts/spack-rebuild-slurm.sh <new-version>` as the single
  command that encodes "catch up to hive's next version" from here on.

- [ ] **Step 1: Write the failing test**

```bash
cat > scripts/test-spack-rebuild-slurm.sh <<'EOF'
#!/usr/bin/env bash
# test-spack-rebuild-slurm.sh — offline checks on spack-rebuild-slurm.sh.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/spack-rebuild-slurm.sh"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT missing"; exit 1; }
[ -x "$SCRIPT" ] || { echo "FAIL: $SCRIPT not executable"; fail=1; }
check "takes the target version as its one required argument" \
  'VERSION="\$\{1:?' "$SCRIPT"
check "updates the group_vars pin" 'slurm_spack_version' "$SCRIPT"
check "stages the new build via the normal head converge" \
  'site\.yml --tags head' "$SCRIPT"
check "runs the gated cutover playbook with explicit confirm" \
  'cutover-slurm-spack\.yml -e confirm=yes' "$SCRIPT"
check "rebuilds the compute image" 'site\.yml --tags image' "$SCRIPT"
check "rolls the compute nodes" 'rolling-reboot-compute\.sh' "$SCRIPT"
check "pauses for confirmation before the destructive cutover step" \
  'read -r -p' "$SCRIPT"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
EOF
chmod +x scripts/test-spack-rebuild-slurm.sh
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bash scripts/test-spack-rebuild-slurm.sh`
Expected: `FAIL: .../spack-rebuild-slurm.sh missing`

- [ ] **Step 3: Write `scripts/spack-rebuild-slurm.sh`**

```bash
#!/usr/bin/env bash
#
# spack-rebuild-slurm.sh — bump this cluster's Slurm to a new version and
# roll it out cluster-wide, matching hive's version whenever it moves.
# Encodes the sequence proven by hand for 26.05.1 (docs/superpowers/plans/
# 2026-08-19-slurm-spack-version-parity.md, Tasks 3/4/7): stage the Spack
# build, cut over the controller, rebuild the compute image, roll the nodes.
#
# Run FROM THE HEAD, as root, from /root/cluster.
# Usage: ./scripts/spack-rebuild-slurm.sh 26.11.0
set -euo pipefail

VERSION="${1:?usage: $0 <slurm-version, e.g. 26.11.0>}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "=== Bumping slurm_spack_version to $VERSION in ansible/group_vars/all/main.yml ==="
sed -i "s/^slurm_spack_version: .*/slurm_spack_version: \"$VERSION\"/" \
  "$REPO_ROOT/ansible/group_vars/all/main.yml"
grep -q "slurm_spack_version: \"$VERSION\"" "$REPO_ROOT/ansible/group_vars/all/main.yml" \
  || { echo "ERROR: failed to update slurm_spack_version" >&2; exit 1; }

echo "=== Staging the $VERSION build (safe, additive -- does not touch the live controller) ==="
( cd "$REPO_ROOT/ansible" && ansible-playbook site.yml --tags head )

echo
echo "Staged build complete. This is the point of no easy return: the next"
echo "step stops the live slurmctld/slurmdbd and cuts over to $VERSION."
echo "Confirm no critical jobs are mid-submission (running jobs are safe --"
echo "they're supervised by slurmd, independent of controller uptime)."
read -r -p "Proceed with the live cutover to Slurm $VERSION? [y/N] " reply
[ "$reply" = "y" ] || [ "$reply" = "Y" ] || { echo "Aborted before cutover."; exit 1; }

echo "=== Cutting over the controller to $VERSION ==="
( cd "$REPO_ROOT/ansible" && ansible-playbook playbooks/cutover-slurm-spack.yml -e confirm=yes )

echo "=== Rebuilding the compute image with the matching slurmd ==="
( cd "$REPO_ROOT/ansible" && ansible-playbook site.yml --tags image )

echo
echo "Image rebuilt. Rolling the compute nodes now applies it -- Slurm only"
echo "tolerates one version of controller/worker skew, so do this promptly."
read -r -p "Roll all compute nodes now? [y/N] " reply2
[ "$reply2" = "y" ] || [ "$reply2" = "Y" ] || { echo "Cutover done; roll nodes manually with ./scripts/rolling-reboot-compute.sh when ready."; exit 0; }

"$REPO_ROOT/scripts/rolling-reboot-compute.sh"

echo "=== Slurm $VERSION rollout complete cluster-wide ==="
```

- [ ] **Step 4: Run the test again to verify it passes**

Run: `bash scripts/test-spack-rebuild-slurm.sh`
Expected: `ALL PASS`

- [ ] **Step 5: Run the full offline suite one more time**

```bash
bash scripts/test-all.sh
```

Expected: no new failures beyond the two pre-existing, documented ones.

- [ ] **Step 6: Commit**

```bash
git checkout -b feat/spack-rebuild-slurm-script
git add scripts/spack-rebuild-slurm.sh scripts/test-spack-rebuild-slurm.sh \
        ansible/group_vars/all/main.yml
git commit -m "feat(scripts): generalize the Slurm version-bump procedure

Extracted from the manual sequence proven for 26.05.1 (stage build,
gated cutover, image rebuild, rolling reboot). This is the actual
'maintain lockstep with hive indefinitely' deliverable -- a future
hive version bump is ./scripts/spack-rebuild-slurm.sh <version>,
pausing for explicit confirmation before the destructive cutover and
again before rolling compute nodes."
git push -u origin feat/spack-rebuild-slurm-script
gh pr create --base main --title "feat(scripts): generalize the Slurm version-bump procedure"
```

---

## Self-Review Notes (writing-plans skill checklist, completed while authoring this plan)

**Spec coverage:**
- Architecture #1 (Spack bootstrap) → Task 3, Step 3.
- Architecture #2 (external packages, munge exception) → Task 1 (verification) + Task 3, Step 3.
- Architecture #3 (versioned prefix) → Task 3 (discovered via `spack location`, not hardcoded) + Task 4/5 (both look it up live rather than assuming a path).
- Architecture #4 (uninstall OpenHPC packages) → Task 4, Step 3.
- Architecture #5 (hand-written systemd units from upstream) → Task 2.
- Architecture #6 (slurmd baked into image) → Task 5.
- Architecture #7 (real Lmod modulefile) → Task 4, Step 3.
- Architecture #8 (repeatable version-bump procedure) → Task 8.
- Validation/cutover/rollback section → Task 4 (mysqldump, stop-before-remove, verification) + Task 7 (execution runbook, explicitly gated).
- Open verification items → Task 1 (spike) resolves all of them before Task 2+ depend on the answers.
- "Out of scope for first pass" (don't build the general script first) → enforced by Task 8 being last and explicitly gated on Task 7 having run once by hand.

**Placeholder scan:** no TBD/TODO. Task 1's exploratory steps give exact
commands and exact success criteria even though their *output* (e.g. the
correct MariaDB Spack package name) isn't knowable until run — that's a
spike by nature, not a placeholder; Task 3+ consume the findings file as a
concrete interface, not a guess.

**Type/name consistency:** `slurm_spack_version` (group_vars) and
`slurm_spack_prefix` (fact, computed via `spack location -i`, never
hardcoded) are used identically across Tasks 3, 4, 5, and 8. The systemd
templates from Task 2 expose exactly `slurm_spack_prefix` and are consumed
unchanged in Task 4.
