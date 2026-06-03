# Slurm Cluster Design — Fiehnlab `kvm-node` Fleet

**Date:** 2026-06-03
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
| Package source | **OpenHPC 3.x** on **Rocky/Alma Linux 9** | Version-matched prebuilt Slurm/MPI RPMs — no compiling |
| Head node | **`HEAD_NODE` = smallest box** (TBD from inventory) | Save high-core/RAM boxes for compute |
| Control-plane shape | Single head node (collapsed roles) | YAGNI for 11 nodes; HA path noted for later |
| Container runtime | **Apptainer** (primary) | Unprivileged, MPI-friendly, pulls `docker://` from AWS ECR |
| Shared FS | **BeeGFS with HA (buddy mirroring), day one** | Parallel throughput + no SPOF + capacity pooling; chosen over GlusterFS (legacy, weak at parallel I/O & small files) |
| Storage placement | **2 dedicated storage nodes** (not hyperconverged) | Keeps storage-daemon jitter off MPI compute nodes; clean failure domains for mirroring |
| Node split | **1 head + 2 storage + 8 compute** | Minimum for full HA; storage grows additively (no migration) |
| MPI stack | **OpenMPI 5 + PMIx + UCX** (OpenHPC) | `srun`-launched MPI works across nodes out of the box |
| Accounting | **slurmdbd + MariaDB** day one | Cheap to add now, painful to retrofit |
| Head-node config mgmt | **Ansible** (in git) | The only stateful machine stays reproducible/rebuildable |

## 5. Architecture

### 5.1 Node roles

| Role | Node(s) | Responsibilities |
|------|---------|------------------|
| **Head / login / provisioning** | `HEAD_NODE` (smallest of the 11) | Warewulf server (DHCP/TFTP/HTTP-iPXE + image store), `slurmctld`, `slurmdbd` + MariaDB, Munge key authority, **BeeGFS management daemon (`beegfs-mgmtd`)** (lightweight), chrony time source, user login/submit host |
| **Storage** | **2 dedicated** (most/best disks — TBD from inventory) | BeeGFS **metadata (`beegfs-meta`) + storage (`beegfs-storage`)** services, configured as **buddy-mirror pairs** across the two nodes; also BeeGFS clients |
| **Compute** | **8 nodes** | PXE-boot the shared image, provisioned thin-on-disk; run `slurmd` + `munged`; **BeeGFS client** (kernel module baked into the image); local disk exposed as node-local scratch |

Collapsing the *control* roles (Slurm ctld/dbd, Warewulf, BeeGFS mgmtd) onto the
single small `HEAD_NODE` is correct for this size (YAGNI). The **data** plane is
made HA from day one via BeeGFS buddy mirroring across the 2 storage nodes —
losing a whole storage node does not lose data. The remaining accepted risk is
the *control* plane: `HEAD_NODE` is still a SPOF for scheduling/provisioning.
Mitigation path (not built day one): add a backup `slurmctld` and relocate
`slurmdbd` to a storage node. Recorded as future work.

### 5.2 Network / PXE

- **Cluster-internal network** on each node's provisioning NIC. Head serves
  **DHCP + TFTP + HTTP (iPXE)**; compute nodes boot from it.
- **Static-by-MAC** addressing so node names map cleanly to IPs, e.g.
  `kvm-node-3 → 10.0.0.13` … `kvm-node-12 → 10.0.0.22` (final scheme set at
  build time). Warewulf keys each node by its provisioning-NIC MAC.
- **Uplink NIC** on `HEAD_NODE` to the campus network for user SSH, registry
  pulls, and package mirrors. Compute nodes reach the internet (for image
  builds / `apptainer pull`) via the head (NAT) only as needed.

### 5.3 Shared storage — BeeGFS (HA from day one)

A **single BeeGFS filesystem** serves the whole cluster — chosen over GlusterFS
(legacy/maintenance-mode, weak at parallel throughput and small-file/metadata
workloads) and over a separate NFS tier (reintroduces a SPOF and a second
system to maintain).

- **Services:**
  - `beegfs-mgmtd` (management/registry) on `HEAD_NODE` — lightweight.
  - `beegfs-meta` + `beegfs-storage` on **both** dedicated storage nodes.
  - `beegfs-client` (kernel module) on compute nodes + head, baked into the
    Warewulf image so all 8 compute nodes get it identically.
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

**Pending node inventory:** the two storage nodes should be whichever boxes
have the most/best data disks; confirm per-node disk layout and whether BeeGFS
targets sit on raw disks (JBOD, relying on cross-node mirroring) or local RAID.

### 5.4 Slurm configuration

- **Partitions:**
  - `compute` (default) — all 8 compute nodes, for array/pipeline jobs.
  - `mpi` — same 8 nodes, tuned for tightly-coupled jobs (`--exclusive`
    allocation, topology-aware). Overlapping partitions on the same nodes is
    intentional and supported.
- **MPI:** OpenMPI 5 with **PMIx** + **UCX** from OpenHPC; `srun` launches MPI
  ranks directly. Tightly-coupled jobs request exclusive nodes.
- **Resource enforcement:** Linux **cgroups** (cores/memory) via Slurm cgroup
  plugin.
- **Auth:** **Munge** shared-secret across head + all compute (mandatory).
- **Time:** **chrony** disciplined to `HEAD_NODE` (Munge requires close clock
  sync).
- **Accounting:** `slurmdbd` + MariaDB on `HEAD_NODE` from day one.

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
  container chroot → `wwctl container build` → reboot compute nodes. All 8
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

- **Node inventory:** per node — CPU model/core count, RAM, **full disk
  layout** (count/size/type of disks, RAID controller), and
  **provisioning-NIC MAC address**. Used to (a) pick the smallest box as
  `HEAD_NODE`, (b) pick the **two best-disk boxes as storage nodes**,
  (c) populate Warewulf MAC mapping, (d) set Slurm node specs, (e) size
  BeeGFS targets.
- **IP plan:** confirm cluster subnet + uplink details.
- **Registry credentials:** AWS ECR access — region, account ID, and auth
  method (IAM role on head vs. access keys) for `aws ecr get-login-password`.
- **User accounts source:** local users vs. campus LDAP/AD for `/home` + Slurm.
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

- Final IP/subnet scheme and VLAN choice for the provisioning network.
- Rocky vs. Alma 9 (functionally equivalent; pick one).
- User identity source (local vs. LDAP/AD).
