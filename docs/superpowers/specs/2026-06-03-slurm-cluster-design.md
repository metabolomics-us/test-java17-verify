# Slurm Cluster Design — Fiehnlab `kvm-node` Fleet

**Date:** 2026-06-03 (rev. 2026-06-04: node roles assigned from hardware
inventory; network/distro/identity decided — design complete;
rev. 2026-06-09: head NIC layout corrected to 10G ens1f0/ens1f1 — inventory
had missed the i40e add-in card, see §4 and §5.2 correction notes)
**Status:** Approved design (pre-implementation)
**Author:** Diego Pedrosa (dpedrosa@ucdavis.edu) with Claude

## 1. Goal

Stand up a Slurm HPC cluster on the 11 bare-metal `kvm-node` servers while
**minimizing ongoing manual intervention and per-node OS/software
installation and updates.** The guiding principle: manage *one* OS image and
*one* stateful control node — not eleven independently-maintained machines.

## 2. Context & Constraints (from brainstorming)

- **Hardware:** 11 bare-metal physical servers — `kvm-node-1`, `kvm-node-3`
  … `kvm-node-12` (note: no `kvm-node-2`). Despite the `kvm` hostnames, these
  run as bare metal — **no VM layer** (better for tightly-coupled MPI: no
  virtualization jitter).
  - **`kvm-node-7` is unreachable** (2026-06-04). Decision: **design for the
    10 reachable nodes**; node-7 joins later as a trivial Warewulf add
    (register MAC, PXE boot) if it comes back.
  - Inventory collected 2026-06-04 (`inventory/nodes.md`): six identical HP
    DL360 G7 (12c/63 GB/1 TB NVMe/10G), two Silicon Mechanics R308.v6
    (16c/126 GB/1 TB NVMe/dual 10G), one Supermicro outlier `kvm-node-9`
    (12c/**252 GB**/2×1.8 TB + 2×232 GB SSD/10G bond), and one R335.v5
    `kvm-node-12` (12c/126 GB/RAID HDD + 1 TB NVMe/**1G NICs only** — *see
    2026-06-09 correction: a 2-port 10G i40e add-in card was missed; the box
    has 10G; onboard 1G eno1/eno2 are disabled*).
- **Network:** We own the subnet/DHCP/switch → PXE/network-boot is available.
- **Starting state:** Wipe & repurpose. The previous Docker Swarm workloads
  (MONA, binvestigate, splash, registry, etc.) are retired/moved off these
  nodes. Clean slate.
- **Workloads (all three):**
  1. **Containerized OCI jobs** — the lab's images live in **AWS ECR**. (The
     old private registry `eros.fiehnlab.ucdavis.edu` is decommissioned —
     ECR is the single source.)
  2. **Metabolomics pipelines** — R/Python/MS-data processing; mostly
     embarrassingly-parallel array jobs.
  3. **Tightly-coupled MPI** — multi-node parallel jobs needing consistent
     MPI/libs and low-latency launch.
- **Shared storage:** none yet — we build it. Decision: a **distributed,
  HA filesystem from day one** (BeeGFS), not NFS. Drivers: parallel
  throughput, no single point of failure, capacity aggregation, and avoiding
  a future migration off NFS.

## 3. Approach (selected)

**OpenHPC 3.x + Warewulf 4 — stateless provisioning, thin-on-disk compute
nodes.**

Rejected alternatives (recorded for posterity):
- **Ansible-managed stateful Slurm** — simpler mental model and the sensible
  fallback, but leaves 11 real OS installs to keep from drifting. Kept as the
  resilience fallback; shares kickstart/Ansible bones with this design.
- **NixOS declarative cluster** — best reproducibility/rollback, but the
  HPC/MPI/Apptainer stack is far more DIY and the team is not Nix-fluent.
  Too large a bet for the payoff here.

## 4. Key Decisions

| Decision | Choice | Rationale |
|----------|--------|-----------|
| Provisioning | Warewulf 4 (PXE) | One golden image for all compute nodes |
| Compute boot mode | **Thin-on-disk (persistent)** | Robust, low RAM footprint, local disk reusable as scratch |
| Package source | **OpenHPC 3.x** on **Rocky Linux 9** | Version-matched prebuilt Slurm/MPI RPMs — no compiling. Rocky over Alma: same ecosystem as Warewulf (CIQ), and the OpenHPC reference recipes use it |
| Cluster network | **Reuse `192.168.5.0/24`**, node-N → `.19+N` (as today) | Zero recabling/renumbering; G7s already on it at 10G. The `.1` router owns DHCP (not ours) and reserves node IPs by MAC; head runs **proxyDHCP (dnsmasq)** for PXE boot info only — see §5.2 (rev. 2026-06-08). Old swarm VLANs (prod/test/dev/nvme/nas) are deleted with the wipe |
| User identity | **Local users via Ansible** (in git) | Right size for a lab user list; no external auth dependency. LDAP/sssd migration path if the lab grows |
| Head node | **`kvm-node-12`** | Original rationale (2026-06-03): "only box with **1G NICs** — unfit for BeeGFS/MPI data paths; HW RAID suits the one stateful node." **CORRECTED 2026-06-09:** inventory had missed a 2-port 10G i40e add-in card (only the onboard I350 ports were visible under the old Ubuntu). kvm-node-12 actually has 10G; the "1G-only" rationale is superseded. It remains the head because its HW RAID and stateful-control suitability are unchanged. See §5.1 and §5.2 for the corrected NIC roles. |
| Control-plane shape | Single head node (collapsed roles) | YAGNI for 11 nodes; HA path noted for later |
| Container runtime | **Apptainer** (primary) | Unprivileged, MPI-friendly, pulls `docker://` from AWS ECR |
| Shared FS | **BeeGFS with HA (buddy mirroring), day one** | Parallel throughput + no SPOF + capacity pooling; chosen over GlusterFS (legacy, weak at parallel I/O & small files) |
| Storage placement | **2 dedicated storage nodes** (not hyperconverged) | Keeps storage-daemon jitter off MPI compute nodes; clean failure domains for mirroring |
| Storage nodes | **`kvm-node-10` + `kvm-node-11`** | Identical R308.v6 boxes: symmetric 1 TB NVMe buddy-mirror pair, dual 10G, 126 GB RAM. Symmetry beats raw capacity — pairing node-9's 3.6 TB against a 1 TB partner would strand ~2.6 TB (mirror bounded by the smaller node) |
| Fat compute | **`kvm-node-9`** stays compute | Its 252 GB RAM serves big-memory jobs; its 2×1.8 TB SSDs become premium node-local scratch |
| Node split | **1 head + 2 storage + 7 compute** (8 when node-7 returns) | Minimum for full HA; storage grows additively (no migration) |
| MPI stack | **OpenMPI 5 + PMIx + UCX** (OpenHPC) | `srun`-launched MPI works across nodes out of the box |
| Accounting | **slurmdbd + MariaDB** day one | Cheap to add now, painful to retrofit |
| Head-node config mgmt | **Ansible** (in git) | The only stateful machine stays reproducible/rebuildable |

## 5. Architecture

### 5.1 Node roles

| Role | Node(s) | Responsibilities |
|------|---------|------------------|
| **Head / login / provisioning** | **`kvm-node-12`** (2× 10G i40e add-in card + 1G onboard I350 disabled; hardware RAID) — *corrected 2026-06-09: originally recorded as "1G-only"* | Warewulf server (DHCP/TFTP/HTTP-iPXE + image store), `slurmctld`, `slurmdbd` + MariaDB, Munge key authority, **BeeGFS management daemon (`beegfs-mgmtd`)** (lightweight), chrony time source, user login/submit host |
| **Storage** | **`kvm-node-10` + `kvm-node-11`** (identical R308.v6: 1 TB NVMe, dual 10G, 126 GB RAM) | BeeGFS **metadata (`beegfs-meta`) + storage (`beegfs-storage`)** services on the NVMe, configured as **buddy-mirror pairs** across the two nodes (symmetric → no stranded capacity); also BeeGFS clients |
| **Compute** | **7 nodes**: `kvm-node-1,3,4,5,6,8` (G7) + **`kvm-node-9` (fat: 252 GB RAM, 3.6 TB SSD scratch)**; node-7 rejoins here if revived | PXE-boot the shared image, provisioned thin-on-disk; run `slurmd` + `munged`; **BeeGFS client** (kernel module baked into the image); local disk (1 TB NVMe on G7s; 2×1.8 TB SSD on node-9) exposed as node-local scratch |

Collapsing the *control* roles (Slurm ctld/dbd, Warewulf, BeeGFS mgmtd) onto the
single small `kvm-node-12` (head) is correct for this size (YAGNI). The **data** plane is
made HA from day one via BeeGFS buddy mirroring across the 2 storage nodes —
losing a whole storage node does not lose data. The remaining accepted risk is
the *control* plane: `kvm-node-12` (head) is still a SPOF for scheduling/provisioning.
Mitigation path (not built day one): add a backup `slurmctld` and relocate
`slurmdbd` to a storage node. Recorded as future work.

### 5.2 Network / PXE

- **Cluster network = the existing `192.168.5.0/24`** (untagged on each
  node's current NIC — `ens2f0` on G7s at 10G). **DHCP correction (2026-06-08):**
  the subnet's DHCP server is the `192.168.5.1` router, which we do **not**
  control and cannot turn off. It already reserves each node's IP by MAC and
  serves gateway+DNS, but sends no PXE bootfile. So the head runs **proxyDHCP
  (dnsmasq)** — it supplies **PXE boot info only** and never assigns an address,
  coexisting with `.1` by design (no race, no second address server). The head
  also serves **TFTP (iPXE bootloader) + HTTP (warewulfd image/overlays)**.
  Warewulf's bundled ISC dhcpd is disabled.
- **Static-by-MAC** addressing keeps today's scheme: **node-N →
  `192.168.5.(19+N)`** — `kvm-node-1 → .20` … `kvm-node-12 → .31`
  (`kvm-node-7 → .26` reserved). These come from the **`.1` router's existing
  per-MAC reservations** (verified live); no renumbering anywhere. The
  "known-MACs-only" safety now lives at the warewulfd layer (only registered
  MACs receive a node profile/image) plus the kickstart `%pre` MAC guard.
- **Old swarm VLANs** (`vlan.prod/test/dev/nvme/nas` + their bridges) are
  deleted with the wipe — the cluster uses the untagged subnet only.
- **Uplink NIC** on `kvm-node-12` (head): *(corrected 2026-06-09 — original
  text said "cable eno1 to the campus VLAN"; that was wrong)* The campus
  uplink is **`ens1f0` (10G, i40e add-in card)**: static IP
  `128.120.143.172/24`, gateway `128.120.143.1`, campus DNS
  `128.120.136.129/.133/.134`; this interface carries the **default route**.
  The cluster-fabric interface is **`ens1f1` (10G)**: `192.168.5.31/24`
  (`head_ip`), no default route — directly connected to the 10G cluster
  fabric. Onboard `eno1`/`eno2` (1G I350) are **disabled**. Head networking
  is managed declaratively with **nmstate** (Rocky-native); config lives at
  `provision/nmstate/head-kvm-node-12.yml`, rendered and applied by the
  Ansible head role. Connectivity serves user SSH, registry pulls, and
  package mirrors. Compute nodes reach the internet (for image builds /
  `apptainer pull`) via the head (NAT) only as needed.
- **Subnet note:** `192.168.5.0/24` is physically split across a 1G switch
  and a 10G switch (same subnet, two L2 segments); the cluster data plane
  (BeeGFS/MPI) is the 10G side. proxyDHCP runs on `ens1f1`.
- **Egress routing:** `192.168.5.0/24` already has a working gateway today
  (the nodes' current default route) — it **stays** as the compute nodes'
  egress path after the wipe. Head NAT (above) is the *fallback* only if
  that router is retired; the two must not both be default routes.

### 5.3 Shared storage — BeeGFS (HA from day one)

A **single BeeGFS filesystem** serves the whole cluster — chosen over GlusterFS
(legacy/maintenance-mode, weak at parallel throughput and small-file/metadata
workloads) and over a separate NFS tier (reintroduces a SPOF and a second
system to maintain).

- **Services:**
  - `beegfs-mgmtd` (management/registry) on `kvm-node-12` (head) — lightweight.
  - `beegfs-meta` + `beegfs-storage` on **both** dedicated storage nodes.
  - `beegfs-client` (kernel module) on compute nodes + head, baked into the
    Warewulf image so all compute nodes get it identically.
- **HA:** **buddy mirroring** on both metadata and storage — targets are paired
  across the two storage nodes, so a full node loss keeps the filesystem
  online (degraded, self-heals on return). This is what satisfies "no SPOF"
  for data.
- **Layout:** one namespace serving both `/home` and `/scratch`. Dedicated
  metadata services make small-file `/home` behavior acceptable (far better
  than Gluster); if `/home` metadata ever disappoints, splitting it onto its
  own BeeGFS metadata target is a small, contained migration.
- **Throughput & capacity:** files **stripe** across both storage nodes'
  targets (parallel bandwidth) and their disks **pool** into one namespace
  (capacity aggregation).
- **Growth = no migration:** add a 3rd/4th storage node later, add targets,
  rebalance — the filesystem and mount paths never change. This is the
  "avoid future migration" guarantee.
- **Node-local scratch:** each compute node's local disk remains available as
  fast per-job scratch (`$SLURM_TMPDIR`), complementing BeeGFS.
- **OpenHPC user tools:** `/opt/ohpc/pub` lives on BeeGFS as well.
- **Object storage:** S3/ECR access available via the head uplink for jobs
  that stage data from buckets.

**Resolved by inventory (2026-06-04):** storage nodes are `kvm-node-10` +
`kvm-node-11` — identical 1 TB NVMe targets (JBOD, relying on cross-node buddy
mirroring; no local RAID involved), dual 10G NICs. **Usable mirrored capacity:
~1 TB** day one. `kvm-node-9`'s 2×1.8 TB SSDs were considered and rejected for
the storage tier: buddy mirroring is bounded by the smaller partner, so pairing
9 with a 1 TB box strands ~2.6 TB while costing compute its only 252 GB-RAM
node. If capacity pressure arrives, the additive-growth path (§5.6) applies —
add storage nodes/targets, no migration.

### 5.4 Slurm configuration

- **Partitions:**
  - `compute` (default) — all compute nodes, for array/pipeline jobs.
  - `mpi` — the 6 identical G7 nodes, tuned for tightly-coupled jobs
    (`--exclusive` allocation, topology-aware). Homogeneous nodes keep MPI
    ranks balanced; node-9 (different CPU/RAM) is excluded so it can't skew
    tightly-coupled jobs. Overlapping partitions on the same nodes is
    intentional and supported.
  - `bigmem` — `kvm-node-9` only (252 GB RAM, 3.6 TB local SSD scratch), for
    memory-heavy single-node jobs.
- **MPI:** OpenMPI 5 with **PMIx** + **UCX** from OpenHPC; `srun` launches MPI
  ranks directly. Tightly-coupled jobs request exclusive nodes.
- **Resource enforcement:** Linux **cgroups** (cores/memory) via Slurm cgroup
  plugin.
- **Auth:** **Munge** shared-secret across head + all compute (mandatory).
- **Time:** **chrony** disciplined to `kvm-node-12` (head) (Munge requires close clock
  sync).
- **Accounting:** `slurmdbd` + MariaDB on `kvm-node-12` (head) from day one.

### 5.5 Containers

- **Apptainer** baked into the compute image. Runs unprivileged, integrates
  with Slurm and MPI, and pulls images directly from **AWS ECR**:
  - `apptainer pull docker://<acct>.dkr.ecr.<region>.amazonaws.com/<repo>`
    authenticated via `aws ecr get-login-password` (token TTL ~12h; refresh
    via the ECR credential helper or a small cron/`SBATCH` prolog so long
    job queues don't hit expired tokens).
- Existing OCI images run as batch jobs essentially unchanged.
- **Optional (not default):** enroot + Pyxis for native
  `srun --container-image=...` ergonomics. Add only if Docker-like UX is
  requested.

### 5.6 The update/maintenance model (the payoff)

- **Patch OS / add software to compute nodes:** edit the *one* Warewulf
  container chroot → `wwctl container build` → reboot compute nodes. All
  update identically. No per-node SSH.
- **Head + storage nodes:** managed by a small **Ansible playbook** kept in
  this repo (the 3 stateful machines: head + 2 storage), so they are
  reproducible and rebuildable from git.
- **Add a compute node:** rack it, register its MAC in Warewulf, PXE boot.
  Hardware failure of a compute node is a non-event (reprovision identically).
- **Add storage capacity:** add a storage node via Ansible + BeeGFS target
  registration, then rebalance — no downtime, no mount-path change.

## 6. Components (units, interfaces, dependencies)

1. **Warewulf provisioning** — *What:* serves the compute image + boots nodes.
   *Interface:* `wwctl` CLI + `nodes.conf`/profiles; MAC→node mapping.
   *Depends on:* head NIC, DHCP/TFTP/HTTP, OS image chroot.
2. **Compute OS image (OpenHPC chroot)** — *What:* the single golden Rocky 9
   image with `slurmd`, OpenMPI, Apptainer, Lmod, UCX. *Interface:* built via
   `wwctl container`. *Depends on:* OpenHPC + EPEL repos.
3. **Slurm control plane** — *What:* `slurmctld` + `slurmdbd` + MariaDB.
   *Interface:* `slurm.conf`, `slurmdbd.conf`, `sacctmgr`. *Depends on:* Munge,
   MariaDB, shared `slurm.conf` distributed to compute image.
4. **Munge auth** — *What:* shared-secret authentication. *Interface:*
   `/etc/munge/munge.key` distributed to head + image. *Depends on:* chrony.
5. **BeeGFS filesystem** — *What:* single HA namespace (`/home`, `/scratch`,
   `/opt/ohpc/pub`). *Interface:* `beegfs-mgmtd` on head; `beegfs-meta` +
   `beegfs-storage` (buddy-mirrored) on the 2 storage nodes; `beegfs-client`
   on compute + head; managed via `beegfs-ctl`. *Depends on:* storage-node
   disks/targets, Munge-independent (own auth), kernel client module in image.
6. **Head + storage Ansible** — *What:* reproducible build of the 3 stateful
   nodes (head + 2 storage). *Interface:* `ansible-playbook site.yml` with
   `head`/`storage` roles. *Depends on:* fresh Rocky 9 install on those nodes.

## 7. Prerequisites / inputs needed before build

- **Node inventory:** ✅ **done** (2026-06-04, `inventory/nodes.md`) — drove
  the role assignments in §5.1.
- **Provisioning-NIC MACs:** ✅ **done** (2026-06-04, `inventory/macs.md` /
  `macs.csv`, generated by `scripts/extract-macs.sh` from the collected
  per-NIC permanent MACs). Two physical-layer items remain (not blockers):
  - `kvm-node-9`: its IP rides `bond0` over 4 bonded I350 ports — the
    proposed PXE MAC (`enp7s0f0`) is a guess; confirm the BIOS PXE port.
  - `kvm-node-10`: its only live link (`eno2`) negotiated at **100 Mb** —
    bad cable/switch port on a designated *storage* node; both storage
    nodes' 10G X540 ports are currently uncabled and must be cabled for
    BeeGFS anyway.
- **`kvm-node-7`:** unreachable; diagnose via iLO/physical check at build
  time (not a blocker).
- **IP plan:** ✅ **decided** (2026-06-04; corrected 2026-06-09) — reuse
  `192.168.5.0/24` with the existing node-N → `.19+N` mapping; head campus
  uplink is `ens1f0` (10G, `128.120.143.172/24`, gw `128.120.143.1`), head
  cluster fabric is `ens1f1` (10G, `192.168.5.31/24`); onboard `eno1`/`eno2`
  disabled (§5.2).
- **Registry credentials:** AWS ECR access — region, account ID, and auth
  method (IAM role on head vs. access keys) for `aws ecr get-login-password`.
- **User accounts source:** ✅ **decided** (2026-06-04) — local users defined
  in the Ansible repo (single source in git), baked into head + compute
  image; LDAP/sssd is the later migration path if needed.
- **BeeGFS interconnect:** confirm NIC/bandwidth between storage and compute
  (BeeGFS rides TCP/IP; RDMA optional if the hardware supports it).

## 8. Validation / testing strategy

Per project standards, validate in layers (no "it should work"):

- **Provisioning smoke:** one compute node PXE-boots the image, appears
  `idle` in `sinfo`.
- **Auth/sched integration:** `srun -N1 hostname` succeeds; `sacct` records it.
- **Array job:** submit a multi-task array, confirm scheduling + accounting.
- **MPI job:** `srun -N2 --mpi=pmix ./mpi_hello` runs ranks across two nodes.
- **Container job:** inside an `sbatch` job, authenticate to ECR and
  `apptainer run docker://<acct>.dkr.ecr.<region>.amazonaws.com/<repo>`.
- **Storage mount:** `beegfs-ctl --listnodes` shows all services; client
  mounts `/home` + `/scratch` on every node; write from a job, read on head.
- **Storage throughput:** parallel write from multiple nodes shows aggregate
  bandwidth scaling across both storage targets (striping works).
- **Storage HA failover drill:** hard-stop one storage node mid-write; the
  filesystem stays online from its buddy mirror, the job completes, and the
  node self-heals/resyncs on return. This proves "no SPOF" for data.
- **Update drill:** add a package to the image, rebuild, reboot one node,
  confirm the package is present — proving the one-image update model.
- **Rebuild drill:** wipe a compute node, PXE-reprovision, confirm it rejoins
  `idle` with no manual steps.

## 9. Out of scope (YAGNI for now)

- HA **control** plane (backup `slurmctld`, off-head `slurmdbd`) — path noted,
  not built day one. (Note: the **data** plane *is* HA from day one via BeeGFS
  buddy mirroring — this exclusion is only about Slurm scheduling/provisioning.)
- Scaling the storage tier beyond 2 nodes — supported and additive, but not
  built until throughput/capacity demands it.
- enroot/Pyxis — only if requested.
- GPU scheduling — no GPU workload identified; add `gres.conf` later if GPUs
  arrive.
- Migrating the retired Docker Swarm services — they are leaving these nodes.

## 10. Open items to resolve during planning

All design decisions are made (network scheme, Rocky 9, local identity —
2026-06-04). What remains is **physical-layer work at build time**:

- Confirm `kvm-node-9`'s BIOS PXE port (proposed `enp7s0f0` is a guess —
  see `inventory/macs.md`).
- Fix `kvm-node-10`'s 100 Mb link and cable both storage nodes' 10G X540
  ports (required for BeeGFS throughput).
- ~~Cable `kvm-node-12 eno1` to the campus/public VLAN~~ — **DONE /
  CORRECTED 2026-06-09:** campus uplink is `ens1f0` (10G), already cabled
  and live at `128.120.143.172/24`; `eno1`/`eno2` are disabled (§5.2).
- `kvm-node-7`: diagnose (iLO/physical) — rejoins as 8th compute node via
  Warewulf MAC registration when available.
