# Cluster Live Rebuild — Execution Runbook (Plan B)

> **For agentic workers:** This is an **operator-in-the-loop, destructive, live-hardware** runbook,
> not a code/TDD plan. The operator (Diego) drives the rebuild by following
> `docs/runbooks/tutorial/00..08`; Claude drives every automatable command, verifies each phase's
> GATE before advancing, and **STOPS at every `⛔ PAUSE` marker** for explicit operator go-ahead.
> Steps use checkbox (`- [ ]`) syntax for tracking. Do not batch past a failed GATE.

**Goal:** Wipe the entire running 11-node cluster to bare metal and rebuild it from zero by
following the Plan A tutorial live, proving the from-scratch path works end-to-end on real hardware.

**Architecture:** Two-phase control model — Phase 0 the **workstation** (VLAN 40) OS-installs the head
over IPMI; from Phase 1 on the **head** is the Ansible control node. Compute nodes are stateless
(Warewulf PXE image); head + storage are stateful (kickstart + Ansible). Power/PXE actions run from
the **workstation** (the head cannot route to the `192.168.40.0/24` BMC subnet); converge/registration
run from the **head**.

**Tech Stack:** Rocky Linux 9, Ansible (`site.yml` tag-gated + `playbooks/*.yml`), Warewulf 4.7
(proxyDHCP via dnsmasq), Slurm (OpenHPC), BeeGFS (buddy-mirrored), Prometheus/Grafana, IPMI 2.0
(`ipmitool` + SMCIPMITool/iKVM for head vmedia).

## Global Constraints

- **Credentials are NEVER stored.** IPMI/iLO passwords and the Ansible vault password are entered
  interactively each session, exported into the environment for the command that needs them, and
  never written to a file in the repo. Marked `🔑 CREDENTIAL` at each point of use.
- **IPMI/power/PXE runs from the WORKSTATION** (`192.168.40.106`, VLAN 40). The head has **no route**
  to `192.168.40.0/24`. Converge/registration/`beegfs-ctl`/`sinfo` run from the **head**.
- **BMC address map:** node cluster IP `192.168.5.N` → BMC `192.168.40.N` (same last octet).
  Head BMC `192.168.40.31` (Supermicro ATEN). G7 compute = HP iLO3. Storage = Supermicro ATEN.
- **No Redfish anywhere** — IPMI 2.0 only. Head virtual media needs SMCIPMITool `wsiso mount` or the
  web iKVM (ipmitool cannot mount ISOs on this BMC).
- **Data is disposable** (operator decision 2026-06-23) — no pre-wipe backup. ALL current `/home`,
  `/scratch`, `/opt/ohpc/pub` data is permanently destroyed.
- **Storage is wiped to bare metal** (operator decision 2026-06-23) — node-10/11 get a fresh Rocky
  PXE-install, not just a BeeGFS rebuild. This requires **Phase 2a** below, which the tutorial lacks.
- **`⛔ PAUSE` = stop and get explicit operator confirmation** before running the next (irreversible)
  command. Every disk-wipe / power-cycle of a fresh chassis is a pause point.
- **Single common G7 iLO password** for nodes 1,3,4,5,6,7,8 (user `diego`); node-9 + head + storage
  are Supermicro (user `diego`). node-6 iLO sometimes needs a retry.
- **Abort policy:** if any GATE fails, STOP. Do not proceed to the next phase. Diagnose using the
  tutorial's Troubleshooting section + `docs/runbooks/operations.md`. The cluster is already being
  rebuilt from zero, so the rollback is "fix forward / re-run the phase," not "restore old state."

---

## Pre-flight gap fixes (do BEFORE going live — these block a verbatim tutorial run)

The tutorial was offline-tested only. Two gaps will break a true from-scratch run; fix them in the
repo first, on this branch, so the operator can follow the tutorial without hitting a wall.

### Task 0: Arm the storage nodes for from-scratch PXE install

**Files:**
- Modify: `ansible/inventory/hosts.ini` (add `pxe_install=true` to node-10/11 — temporary, removed in Phase 2a Step 7)
- Reference: `ansible/roles/head/tasks/pxe-install.yml`, `ansible/roles/head/templates/rocky-install.ipxe.j2`,
  `ansible/render-kickstarts.yml`, `provision/kickstart/storage-node.ks.j2`

**Why:** `docs/runbooks/tutorial/04-provision-storage.md` assumes node-10/11 are *already installed*.
For a bare-metal wipe they are not. The PXE-installer capability exists but `pxe_install` is set
**nowhere** in inventory, so nothing arms it. Phase 2a uses it; this task makes it real.

- [ ] **Step 1: Confirm `storage_10g_mac` is set for both storage hosts** (the kickstart `%pre` guard
      and the MAC-named rendered file both depend on it)

Run from repo root:
```bash
grep -nE 'kvm-node-1[01]|storage_10g_mac' ansible/inventory/hosts.ini
```
Expected: node-10 row carries `storage_10g_mac=0c:c4:7a:78:a4:b7`, node-11 `0c:c4:7a:7c:35:5d`.
If absent, add them (these are the captured X540 `eno4` MACs from `docs/runbooks/preflight.md` §B).

- [ ] **Step 2: Do NOT commit `pxe_install=true` long-term** — it is a live arming flag. It is set in
      Phase 2a and removed in Phase 2a Step 7. Note this in the runbook only; the durable repo change is
      Step 1 (the MACs) + Task 1 (the tutorial fix).

### Task 1: Patch tutorial step 04 to cover storage from-scratch install

**Files:**
- Modify: `docs/runbooks/tutorial/04-provision-storage.md`

**Why:** So the tutorial the operator is following is actually correct for a from-zero run.

- [ ] **Step 1: Insert a "Phase 2a: PXE-install the storage OS" section before the current step 1**,
      documenting: set `pxe_install=true`, `ansible-playbook render-kickstarts.yml`,
      `ansible-playbook site.yml --tags head` (re-renders dnsmasq with the ksinstall tags armed),
      PXE-boot each storage node from the workstation (MAC `%pre` guard protects the wrong chassis),
      wait for SSH, then remove `pxe_install=true`. The exact commands are in **Phase 2a** below —
      copy them verbatim into the tutorial.

- [ ] **Step 2: Change the opening line** of 05 from "Both nodes are already installed…" to note that
      a from-scratch build runs Phase 2a first, and an add-a-node build (nodes already up) skips it.

- [ ] **Step 3: Commit the gap fixes**
```bash
git add ansible/inventory/hosts.ini docs/runbooks/tutorial/04-provision-storage.md
git commit -m "fix(tutorial): cover storage from-scratch PXE install (Plan B gap)"
```

### Task 2: Readiness gate (workstation) — confirm before any wipe

- [ ] **Step 1: Tooling present on workstation**
```bash
ansible --version && ipmitool --version && git --version
/opt/smcipmitool/SMCIPMITool 2>&1 | head -1   # version banner
```
GATE: all four print versions.

- [ ] **Step 2: 🔑 CREDENTIAL — confirm IPMI reachability** (operator supplies head BMC creds now;
      do not store)
```bash
read -rsp 'Head IPMI password: ' IPMI_PASSWORD; export IPMI_PASSWORD IPMI_USER=diego
ipmitool -I lanplus -H 192.168.40.31 -U "$IPMI_USER" -E chassis status | grep 'System Power'
```
GATE: `System Power : on`. (Repeat-spot-check one G7, e.g. `-H 192.168.40.20`, with the common iLO pw.)

- [ ] **Step 3: Rocky 9 DVD ISO present + ready on workstation**
```bash
ls -lh "$ISO"   # ~9–10 GB; sha256-verify against the official Rocky checksum
```

- [ ] **Step 4: Vault password file staged for handoff** (will land at `~/.fiehnlab-vault-pass`
      on the head in Phase 1; confirm the operator has the password to type).

- [ ] **Step 5: ⛔ PAUSE — POINT OF NO RETURN.** From here the working cluster is destroyed.
      Operator confirms: maintenance window open, no jobs that matter running, all four GATEs above green.
      **Get explicit "go" before Phase 0.**

---

## Phase 0 — Install the head (tutorial 02) · run from WORKSTATION

**Deliverable:** Rocky 9 on kvm-node-12, reachable over SSH, repo + Ansible on the head.

- [ ] **Step 1: ⛔ PAUSE — head OS wipe.** Confirm `192.168.40.31` is the head before proceeding.
- [ ] **Step 2: 🔑 CREDENTIAL — start the install** (`IPMI_USER`/`IPMI_PASSWORD`/`ISO`/`SMCIPMITOOL`
      in env, never stored). Follow `02-bootstrap-head.md` §"Phase 0a":
```bash
IPMI_USER=diego IPMI_PASSWORD="$IPMI_PASSWORD" ISO="$ISO" \
SMCIPMITOOL=/opt/smcipmitool/SMCIPMITool ./bootstrap/install-head.sh
```
- [ ] **Step 3: Attach virtual media within ~30–60 s** (SMCIPMITool `wsiso mount` or web iKVM) — the
      script prints the exact command. The kickstart `%pre` guard (`0c:c4:7a:6b:70:db`) aborts on the
      wrong chassis.
- [ ] **Step 4: Watch the install over SOL** (second terminal):
      `ipmitool -I lanplus -H 192.168.40.31 -U diego -E sol activate`. Install takes 10–20 min, then powers off.
- [ ] **Step 5: GATE — head reachable**
```bash
ssh root@128.120.143.172 hostname    # campus uplink, available at first boot
```
Expected: `kvm-node-12`. (Fabric `ssh root@192.168.5.31` also works.)
- [ ] **Step 6: 🔑 Handoff — clone repo + install Ansible on the head** (`02` §"Phase 0b"):
```bash
HEAD=root@128.120.143.172 REPO=https://github.com/metabolomics-us/cluster.git \
BRANCH=main ./bootstrap/handoff.sh
```
> Note: `handoff.sh` clones **`main`**. The Plan B gap fixes (Tasks 0/1) live on this branch —
> either merge them to `main` first, or set `BRANCH=docs/plan-b-live-rebuild` for the rebuild.
- [ ] **Step 7: GATE** — handoff prints `Control node is now the head … repo at /root/cluster`.
      Repo present: `ssh root@128.120.143.172 'ls /root/cluster/ansible/site.yml'`.

**PHASE 0 GATE:** head OS up, SSH-reachable on both NICs, `/root/cluster` cloned, Ansible installed.
A diverged head repo is now impossible — it was freshly cloned. **STOP if any sub-GATE failed.**

---

## Phase 1 — Converge the head (tutorial 03) · run from HEAD

**Deliverable:** full control plane (Warewulf, Slurm, dnsmasq proxyDHCP, BeeGFS mgmtd, monitoring),
compute image built, all compute MACs registered.

- [ ] **Step 1: 🔑 CREDENTIAL — vault password file on the head**
```bash
ssh root@128.120.143.172
printf '%s' '<vault-password>' > ~/.fiehnlab-vault-pass && chmod 600 ~/.fiehnlab-vault-pass
```
- [ ] **Step 2: bootstrap-head preflight** (`03` §2): `cd /root/cluster/ansible && ansible-playbook playbooks/bootstrap-head.yml`
      GATE: vault decrypts (`ansible-vault view group_vars/all/vault.yml` works).
- [ ] **Step 3: Full converge** (`03` §3): `ansible-playbook site.yml`
      (applies `common`→`head`→`image`→`register`→`storage`→`monitoring`; `storage` is a no-op until
      Phase 2 since storage hosts aren't up yet — expected.)
- [ ] **Step 4: GATE — head healthy** (`03` §4): each returns active/present:
```bash
systemctl is-active warewulfd slurmctld slurmdbd dnsmasq beegfs-mgmtd prometheus grafana-server
ss -ulnp | grep ':67'                       # dnsmasq proxyDHCP (NOT a full DHCP server)
ls /var/lib/tftpboot/undionly.kpxe          # iPXE bootfile staged
```
- [ ] **Step 5: GATE — compute MACs registered** (`03` §5): `wwctl node list -a | grep kvm-node`
      Expected: 8 rows (nodes 1,3,4,5,6,7,8,9) with IPs `.20 .22 .23 .24 .25 .26 .27 .28` and burned-in MACs.

**PHASE 1 GATE:** all services active, image built (`wwctl image list` shows the rocky9 image),
8 nodes registered. `sinfo` shows the partitions with **no nodes up yet** — expected. **STOP on failure.**

---

## Phase 2 — Provision storage from bare metal (tutorial 04) · WORKSTATION (PXE) + HEAD (converge)

**Deliverable:** node-10/11 freshly installed, BeeGFS meta+storage up, buddy-mirrored, and the head
mounting `/mnt/beegfs` — so the tier is ready **before** compute boots and mounts it. **This phase
replaces tutorial-04's "already installed" assumption (see Task 1).**

### Phase 2a — PXE-install the storage OS (the tutorial gap; run on HEAD then WORKSTATION)

- [ ] **Step 1: Arm the install (head).** Set `pxe_install=true` for node-10/11 in
      `/root/cluster/ansible/inventory/hosts.ini` (per Task 0).
- [ ] **Step 2: Render the MAC-named kickstarts (head):**
```bash
cd /root/cluster/ansible && ansible-playbook render-kickstarts.yml
ls /srv/provision/ks/0c-c4-7a-78-a4-b7.ks /srv/provision/ks/0c-c4-7a-7c-35-5d.ks   # node-10/11
```
- [ ] **Step 3: Re-render dnsmasq with ksinstall tags armed (head):** `ansible-playbook site.yml --tags head`
      then `systemctl is-active install-assets-http dnsmasq`.
      GATE: `curl -sI http://192.168.5.31:8000/ks/0c-c4-7a-78-a4-b7.ks` → 200.
- [ ] **Step 4: ⛔ PAUSE — storage OS wipe.** The `%pre` MAC guard (`storage_10g_mac`) refuses the
      wrong chassis, but confirm `192.168.40.29` = node-10, `.30` = node-11 before power-cycling.
- [ ] **Step 5: 🔑 CREDENTIAL — install each storage node (workstation), loop-safe:**
```bash
IPMI_USER=diego IPMI_PASSWORD="$IPMI_PASSWORD" ./bootstrap/install-storage.sh   # both; NODES="11" for one
# per node: one-time PXE → kickstart installs + POWERS OFF → poll until off → BMC disk-first → power on.
# Powering off after install means a PXE-first BIOS can't loop; every node behaves identically.
# watch SOL: ipmitool -I lanplus -H 192.168.40.29 -U diego -E sol activate
```
- [ ] **Step 6: GATE — both installed + reachable (head):**
```bash
ansible storage -m ping    # 2 × SUCCESS
```
- [ ] **Step 7: Disarm (head)** — remove `pxe_install=true` + re-render dnsmasq (BMCs are already
      disk-first from step 5):
```bash
sed -i -E 's/ pxe_install=true//' /root/cluster/ansible/inventory/hosts.ini
ansible-playbook site.yml --tags head
```

### Phase 2b — Converge storage (tutorial 04 §2 onward, run from HEAD)

- [ ] **Step 1: `ansible-playbook site.yml --tags common,storage -e storage_wipe=true`**
      (serial:1 per-host setup, then a non-serial finalize play forms the buddy groups).
      **Include `common`** — it installs `node_exporter` on the storage nodes (the `common` role runs on
      `hosts: cluster` = head+storage); a `--tags storage`-only run skips it, leaving node-10/11 invisible
      to Prometheus. (`common` on the head is an idempotent no-op.)
      **The `-e storage_wipe=true` is REQUIRED on a from-scratch rebuild:** Phase 2a reinstalls the
      OS but the BeeGFS data disk (`nvme0n1`) survives, so a stale `format.conf` from the previous
      cluster makes `beegfs-setup-{meta,storage}` skip and the daemons fail to start. The flag zeroes
      `nvme0n1` (DESTRUCTIVE — disposable data only) so setup runs fresh. **Omit the flag** for an
      add-a-node / re-converge where the data must be preserved (default is non-destructive).
- [ ] **Step 2: GATE — targets + buddy groups** (`04` §3–4):
```bash
beegfs-ctl --listnodes --nodetype=meta        # IDs 1,2
beegfs-ctl --listnodes --nodetype=storage     # IDs 101,201
beegfs-ctl --listtargets --nodetype=storage --state   # Online/Good
beegfs-ctl --listmirrorgroups --nodetype=storage      # group: primary 101 → 201
beegfs-ctl --listmirrorgroups --nodetype=meta         # group: primary 1 → 2
```

### Phase 2c — Enable the head BeeGFS client (flip `beegfs_storage_ready`)

- [ ] **Step 1: Flip the gate + mount on the head** (`04` §4.5; the flag defaults false, so the head
      converged with mgmtd-only in Phase 1 — now that storage exists, mount it):
```bash
ansible-playbook site.yml --tags head,storage -e beegfs_storage_ready=true   # head mounts /mnt/beegfs; storage finalize sets the buddymirror pattern
```
- [ ] **Step 2: GATE — head mounted + data-HA pattern** (`04` §5; memory: data must be `buddymirror`,
      not RAID0 — the storage role `setpattern`s it):
```bash
mount | grep beegfs && ls /home /scratch /opt/ohpc/pub
beegfs-ctl --getentryinfo /mnt/beegfs | grep -i buddy
```

**PHASE 2 GATE:** node-10/11 freshly installed; meta+storage Online/Good; both buddy groups present;
head mounts `/mnt/beegfs`; data pattern = buddymirror. The tier is ready for compute. **STOP on failure.**

---

## Phase 3 — Provision compute (tutorial 05) · WORKSTATION (power) + HEAD (verify)

**Deliverable:** all 8 compute nodes PXE-booted into the golden image, `idle` in Slurm, and mounting
BeeGFS (the storage tier from Phase 2 is already up).

- [ ] **Step 1: BIOS PXE order — per-node operator/physical.** Each G7 (1,3,4,5,6,7,8): RBSU (F9) →
      Standard Boot Order (IPL) → 10G NIC (`ens2f0`, "Embedded FlexibleLOM") to **position 1**, disk 2.
      Memory note: G7s need **10G PXE enabled + IPL:1**; the proxyDHCP gPXE→iPXE→pxe-service chain
      (shipped) handles BIOS end-to-end. node-9 (Supermicro): BIOS → Boot → PXE on `enp7s0f0` first —
      **node-9 historically needed a console fix to enable UEFI network boot; budget time for it.**
- [ ] **Step 2: ⛔ PAUSE per node before power-on** — confirm you are cycling the intended chassis
      (compute nodes are stateless, so this only re-images, never wipes a stateful disk — but pause anyway).
- [ ] **Step 3: 🔑 CREDENTIAL — power all compute on (WORKSTATION)** — one script; it owns the .40 BMC
      VLAN. Registration/slurm config are already done head-side (Phase 1), so this only does IPMI:
```bash
# from the WORKSTATION (VLAN 40):
read -rsp 'compute iLO password: ' IPMI_PASSWORD; export IPMI_PASSWORD IPMI_USER=diego
WAIT=1 ./bootstrap/power-compute.sh           # all of 1,3-9: one-time PXE + power on, then wait for idle
unset IPMI_PASSWORD
```
(`power-compute.sh` sets one-time PXE + powers each node on via IPMI, then polls `sinfo` on the head to
`idle`. Per node: `NODES="9"`. Other actions: `ACTION=status|off|cycle`. BMC = `192.168.40.(19+N)`.
The legacy single-node Ansible path is `playbooks/add-compute.yml` (also workstation-run).)
- [ ] **Step 4: GATE — all 8 idle** (from head, `05` §"Verify"): `sinfo`
```
compute*  up  infinite  8  idle kvm-node-[1,3-9]
mpi       up  infinite  7  idle kvm-node-[1,3-8]
bigmem    up  infinite  1  idle kvm-node-9
```
If a node is `down`/`drain`: `sinfo -N -l` (reason), `journalctl -u dnsmasq -f` (PXE), `wwctl node list kvm-node-N`.
- [ ] **Step 5: GATE — compute nodes mount BeeGFS** (storage is up from Phase 2; from head):
```bash
srun -N1 mount | grep beegfs && srun -N1 ls /scratch
```
(BeeGFS client attr cache lags a few seconds across nodes — re-test after a beat if empty.)

**PHASE 3 GATE:** exactly 8 compute nodes `idle` and mounting BeeGFS. **STOP on failure.**

---

## Phase 4 — Validate (tutorial 06) · run from HEAD

**Deliverable:** Slurm + BeeGFS + MPI proven end-to-end; health-check exits 0; monitoring live.

- [ ] **Step 1: Node count GATE:** `sinfo` → 8 compute nodes idle (head is not a compute node).
- [ ] **Step 2: One-time output dir:** `mkdir -p /scratch/$USER`.
- [ ] **Step 3: Submit validation jobs** (`06` §3): `sbatch validation/jobs/{hello-array,beegfs-throughput,mpi-hello}.sbatch`
- [ ] **Step 4: GATE — all three COMPLETED** (`06` §4): `sacct -X --format=JobID,JobName,State,ExitCode | tail`
      → `COMPLETED`/`0:0`. hello-array ≥16 COMPLETED; mpi-hello output shows ≥2 distinct hostnames.
      (If beegfs-throughput fails `Invalid argument`, remove `oflag=direct` from the sbatch `dd` and resubmit.)
- [ ] **Step 5: GATE — health check exits 0** (`06` §5): `ansible-playbook playbooks/health-check.yml`
      → "All nodes healthy or auto-remediated."
- [ ] **Step 6: GATE — BeeGFS HA failover** (`06` §6 / drills.md #8): start a long `dd` to `/scratch`,
      hard-stop one storage node from the workstation (`ipmitool -H 192.168.40.29 … chassis power off`),
      job completes via the buddy, node self-resyncs to Online/Good on power-on.
      (Memory: `sysTargetOfflineTimeoutSecs=200` → up to ~200 s to mark a dead primary offline; clients
      block until then. Restarting head `beegfs-mgmtd` briefly hangs head SSH ~30–60 s — don't panic.)
- [ ] **Step 7: GATE — monitoring** (`06` §7): SSH tunnel `ssh -L 3000:192.168.5.31:3000 root@128.120.143.172`,
      open `http://localhost:3000`, dashboards show live metrics from all nodes.

**PHASE 4 GATE (= Plan B success criteria, from the spec):**
- `sinfo` shows all 8 compute nodes idle (11 hosts total: head + 2 storage + 8 compute).
- All three validation jobs COMPLETED; MPI-hello spans ≥2 nodes.
- `health-check.yml` exits 0.
- BeeGFS targets Online/Good and survive a storage-node power-off.
- Grafana live.

---

## Post-rebuild

- [ ] **Record the run** in `docs/runbooks/drills.md` (date, any deviations, time per phase).
- [ ] **Update project memory** (`beegfs-storage-tier-buildout` / a new `plan-b-live-rebuild` note):
      cluster rebuilt from zero on 2026-06-23, tutorial gaps found + fixed, head repo divergence
      resolved by fresh clone.
- [ ] **Merge the gap fixes** (Tasks 0/1) to `main` via `/gw:merge-it` if not already (so the tutorial
      is durably correct for the next from-scratch build).
- [ ] **Confirm storage BMCs left DISK-FIRST** (set by `install-storage.sh` in Phase 2a Step 5) and
      `pxe_install` removed from inventory (Phase 2a Step 7).

## Self-review notes (gaps this runbook closes vs. a verbatim tutorial run)

1. **Storage from-scratch install** — tutorial 04 assumed pre-installed; Phase 2a + Task 1 add it.
2. **Data-loss warning** — made explicit (disposable, no backup) at the Pre-flight PASS gate.
3. **Head repo divergence** — resolved automatically by `handoff.sh`'s fresh clone (no manual reconcile).
4. **Credential points** — every IPMI/vault use is marked `🔑`; nothing stored.
5. **Machine-per-phase** — every phase header states workstation vs. head (the IPMI locality split).
6. **node-9 BIOS PXE** and **G7 RBSU 10G/IPL:1** quirks called out (historical time-sinks).
7. **Irreversible pauses** — `⛔ PAUSE` before every OS/storage wipe and per-node power-cycle.
