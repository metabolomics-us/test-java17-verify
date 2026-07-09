# Cluster automation + from-scratch tutorial — design

**Date:** 2026-06-23
**Status:** approved (brainstorming)
**Branch:** `feat/cluster-automation-tutorial`

## Goal

Automate as much of the cluster lifecycle as possible — **initialization (from-scratch
creation)**, **node management (add/remove compute + storage)**, and **repair** — and write
a single authoritative **tutorial** that someone can follow to build the whole cluster from
bare metal. Then follow that tutorial live to reach a fully-provisioned cluster:

- `kvm-node-12` — head / login / control plane
- `kvm-node-10`, `kvm-node-11` — storage tier (BeeGFS meta + storage, buddy-mirrored)
- `kvm-node-1,3,4,5,6,7,8,9` — 8 compute nodes (**includes reviving node-7**)

This effort is a **deliberate wipe-and-rebuild from zero** to prove the from-scratch path
truly works, not a doc pass over a running cluster.

## Decisions (locked during brainstorming)

1. **Automation shape: Ansible-first.** Pull as much as possible into Ansible playbooks/roles
   with tags; existing Bash scripts (`ww-build-image.sh`, `ww-register-nodes.sh`,
   `reprovision-node.sh`, …) become thin shims called by the roles, so their existing
   `scripts/test-*.sh` harnesses keep covering them.
2. **Structure: Approach B** — `site.yml` stays the idempotent desired-state converge
   (tagged); imperative lifecycle/repair actions are separate task-oriented playbooks under
   `ansible/playbooks/`. `site.yml` is always safe to re-run; anything destructive is never
   in it.
3. **Control node: split by phase.** Workstation owns the bare-metal/IPMI/head-install phase;
   once the head is up, the Ansible control node moves **onto the head** for image build,
   compute/storage provisioning, and ongoing ops.
4. **Repair scope: all four** — reprovision a node, health-check + auto-resume, add/remove
   nodes, drift detection.
5. **Two implementation plans.** Plan A = automation + tutorial (code/docs/tests, merged via
   PR). Plan B = the live bare-metal rebuild, executed after A merges.
6. **No Redfish anywhere (empirically confirmed 2026-06-23).** Head BMC `192.168.40.31` is a
   Supermicro legacy ATEN IPMI stack — `/redfish/v1/` returns 404 against a live web server.
   G7 compute = iLO3 (pre-Redfish); storage = same Supermicro-ATEN generation. The whole
   fleet is **IPMI 2.0**-driven; no Redfish auto-detect/fallback is written.

## The IPMI locality wrinkle (explicit)

BMCs live on `192.168.40.0/24` (cluster IP `.5.(19+N)` → BMC `.40.(19+N)`), reachable from the
**workstation's VLAN 40 (`192.168.40.106`)**, **not** from the head. Therefore every play that
**power-cycles or forces PXE** (`reprovision`, `add-compute` power-on, `remove-*`) runs **from
the workstation**; head-side plays only do Warewulf registration and then *wait* for nodes to
appear in `sinfo`. Each playbook's header comment and the tutorial state **which machine to run
it from**. This is the one place the "single interface" intentionally splits — because the
networks force it.

## Architecture — two-phase control model

### Phase 0 — Bootstrap (workstation → head, pre-OS, NOT Ansible)

The head has no OS, so this phase can't be Ansible.

- **0a. Head OS install.** From the workstation, mount the Rocky 9 ISO on the head BMC
  (`192.168.40.31`) via **`SMCIPMITool ... wsiso mount`** or the **web iKVM console** (ipmitool
  cannot mount ISOs on this BMC), set one-time boot, power-cycle with
  `ipmitool -I lanplus -H 192.168.40.31 -U <user> -E`. The boot consumes the existing
  `provision/kickstart/head-kvm-node-12.ks` (with its `%pre` MAC-guard). Kickstart lays the OS
  on HW RAID, writes head networking (campus `ens1f0` static + cluster `ens1f1`), authorizes
  `root_ssh_pubkeys`, enables sshd. The head is the **only** node needing virtual media — it
  can't PXE-boot itself because it *is* the PXE server.
- **0b. Handoff.** `bootstrap/handoff.sh` (workstation): `git clone` the repo onto the head,
  `dnf install ansible-core git`, `ansible-galaxy install -r ansible/requirements.yml`, drop the
  vault password file, `ansible-playbook playbooks/bootstrap-head.yml --syntax-check`. Control
  node is now the head.
- **0c. Preflight gate.** `bootstrap-head.yml` re-asserts the `docs/runbooks/preflight.md`
  inputs (gateway/DNS filled, vault present, MACs in `inventory/macs.csv`) early, so a missing
  input fails in seconds.

### Phase 1+ — Converge & operate (from head, Ansible)

`site.yml` keeps its current interface but gains a tag per phase; build order = tag order:

| Tag | What runs | Wraps |
|-----|-----------|-------|
| `common` | baseline, /etc/hosts, users, chrony clients | existing `common` role |
| `head` | network, mariadb, slurm ctld/dbd, warewulf config, pxe, beegfs-mgmtd, containers | existing `head` role (tags added per task file) |
| `image` | build the golden compute image | **new `warewulf_image` role** → `ww-build-image.sh` |
| `register` | write Warewulf node entries from `inventory/macs.csv` | **new `node_register` role** → `ww-register-nodes.sh` |
| `storage` | beegfs meta+storage, buddy groups | existing `storage` role |
| `monitoring` | prometheus, grafana, exporters | existing `monitoring` role |

Full from-scratch converge = `ansible-playbook site.yml` (on head). Targeted = `--tags image`.
The two new roles are thin: `assert` preconditions, run the tested script via `command`, set
honest `changed_when`. **Compute power-on is not in `site.yml`** (needs workstation IPMI) — it's
`add-compute`/`reprovision` in Phase-2 playbooks.

## Repo layout (new / changed)

```
ansible/
  site.yml                      # desired-state converge (tags added) — interface unchanged
  playbooks/                    # NEW — imperative lifecycle/repair, one purpose each
    bootstrap-head.yml          #   post-OS head prep + preflight (workstation→head)
    reprovision.yml             #   wipe+reimage one node (workstation; IPMI)
    add-compute.yml             #   register MAC + slurm.conf + power on (workstation; IPMI)
    remove-compute.yml          #   drain + deregister + slurm.conf (head)
    add-storage.yml             #   kickstart + beegfs targets + buddy group (workstation+head)
    remove-storage.yml          #   drain targets + deregister, redundancy guard (head)
    health-check.yml            #   detect + auto-resume safe cases, report rest (head; cron-safe)
    drift-check.yml             #   --check/diff repo vs live + image hash; report only (head; cron-safe)
  roles/
    head/                       # tags added per task file (no image/register logic here)
    warewulf_image/             # NEW — wraps ww-build-image.sh (tag: image)
    node_register/              # NEW — wraps ww-register-nodes.sh (tag: register)
    common/ storage/ monitoring/  # existing, tags added
bootstrap/                      # NEW — workstation-side, pre-OS
  install-head.sh               #   IPMI vmedia (SMCIPMITool/iKVM) + power; documented manual bits
  handoff.sh                    #   clone repo to head, install ansible+collections
docs/runbooks/tutorial/         # NEW — the from-scratch tutorial (see below)
scripts/                        # existing bash become thin shims the roles call
```

`scripts/*.sh` are **not** deleted — they remain the implementation shims, still covered by the
existing `test-*.sh`.

## Lifecycle & repair playbooks

Each is parameterized by `-e node=kvm-node-7`; header states which machine to run from.

- **`reprovision.yml`** *(workstation — IPMI)* — wipe+reimage one node to `idle`.
  - Compute: `scontrol drain` → IPMI power-cycle → one-time PXE → wait for golden-image boot →
    poll `sinfo` until `idle` → `scontrol resume`. Folds in `reprovision-node.sh`.
  - Storage: re-run node kickstart via vmedia, then `add-storage` logic to rejoin BeeGFS.
    Destructive-confirm required.
- **`add-compute.yml`** *(workstation — IPMI)* — assert MAC in `inventory/macs.csv` →
  `site.yml --tags register` → append `NodeName=`/partition in `slurm.conf.j2`, `--tags head` +
  `scontrol reconfigure` → power on → wait for `idle`. **This is the node-7 revival path.**
- **`remove-compute.yml`** *(head)* — `scontrol drain` (wait for jobs, with timeout) → remove
  from `slurm.conf.j2` + `wwctl node delete` → `scontrol reconfigure`. Flips the
  `inventory/macs.csv` row's `proposed_provisioning=no` (auditable), keeps the row.
- **`add-storage.yml`** *(workstation kickstart, head BeeGFS)* — kickstart
  (`render-kickstarts.yml` exists) → `site.yml --tags storage --limit <node>` → register
  targets → `beegfs-ctl --addmirrorbuddygroup`. Additive, no data migration (architecture §5.3).
- **`remove-storage.yml`** *(head)* — guard against losing buddy-group redundancy; drain
  targets, deregister, report. Destructive-confirm required.
- **`health-check.yml`** *(head — cron-safe)* — auto-resume engine. Detects Slurm
  `down*`/`drain` (transient) → `scontrol resume`; dead `slurmd`/`munge`/`chrony`/`beegfs-client`
  → restart; BeeGFS targets offline → report. **Auto-remediates only safe, reversible cases**;
  anything implying data risk or hardware failure is reported, not touched. Non-zero exit if
  unremediated issues remain.
- **`drift-check.yml`** *(head — cron-safe)* — `site.yml --check --diff` over head+storage plus
  golden-image-hash compare. **Reports only, never fixes.**

**Cross-cutting safety:** destructive playbooks (`reprovision`, `remove-*`) require explicit
`-e confirm=yes` or an interactive `pause`, and reuse the kickstart `%pre` MAC-guard so a
wrong-target run refuses rather than wipes.

## The tutorial

Single authoritative from-scratch guide under `docs/runbooks/tutorial/`. References the existing
runbooks (preflight/operations/drills/monitoring) instead of duplicating; every step is a real
command labeled with which machine to run it on.

```
docs/runbooks/tutorial/
  00-overview.md        # topology, two-phase model, what you need (creds, ISO, VLAN 40 access)
  01-prerequisites.md   # workstation tooling, vault, preflight inputs, inventory/macs.csv
  02-bootstrap-head.md  # Phase 0: IPMI vmedia → head kickstart → handoff (NO Redfish; SMCIPMITool/iKVM)
  03-converge.md        # Phase 1: site.yml (head/image/register/storage/monitoring)
  04-provision-storage.md  # node-10/11 BeeGFS + buddy mirror (before compute, so clients can mount)
  05-provision-compute.md  # add-compute per node (incl. node-7 revival) → 8 idle nodes
  06-validate.md        # sinfo, BeeGFS throughput sbatch, MPI hello, end-to-end job
  07-lifecycle.md       # add/remove compute & storage (day-2)
  08-repair.md          # reprovision, health-check, drift-check; common failure modes
```

`00`–`06` is the linear build path; following it ends at the target topology, all `idle`.
`07`–`08` are day-2 ops.

## Testing strategy (TDD, infra-as-code; no live hardware in CI)

- **New role logic** (`warewulf_image`, `node_register`): extend the `scripts/test-*.sh` pattern
  — assert idempotency markers, MAC-presence, `--check` cleanliness. Green under
  `ansible-playbook --syntax-check` + `ansible-lint`.
- **Playbooks**: `--syntax-check` + `--check` dry-run; negative test that destructive playbooks
  **refuse** without `confirm=yes`.
- **Live smoke** (Plan B, real hardware): `sinfo` shows 11 nodes idle; BeeGFS throughput sbatch
  + MPI-hello complete; `health-check.yml` exits 0.
- `scripts/test-all.sh` (or `make test`) runs every `test-*.sh` + syntax/lint as the pre-merge
  gate.

## The live rebuild (Plan B — after Plan A merges)

Co-executed live; destructive; operator in the loop:

1. Operator supplies credentials interactively (IPMI/iLO/vault — never stored) and confirms each
   destructive step.
2. Operator/physical: rack power, set BIOS PXE/IPL order on G7s, confirm node-7 cabling.
3. Claude drives every automatable command (IPMI vmedia/power, `ansible-playbook`, `sinfo`
   polling) and verifies each phase's success criteria before advancing.
4. Order: Phase 0 → converge → storage → compute (8 nodes incl. node-7) → validate, checking off
   the smoke tests. Storage precedes compute so the BeeGFS tier is up when compute nodes mount it.
   Pause at every irreversible action.

## Out of scope

- Replacing the working Warewulf/Slurm/BeeGFS architecture (this automates the existing design).
- Redfish support (hardware doesn't have it).
- A new top-level CLI/Makefile wrapper beyond `make test` (ruled out — Ansible is the interface).
- UEFI/secure-boot changes; the fabric security posture (accepted per operations runbook).
