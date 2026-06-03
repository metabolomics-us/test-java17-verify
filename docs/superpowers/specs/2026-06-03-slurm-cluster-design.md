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
- **Shared storage:** none yet — we build it.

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
| Shared FS | **NFS** now → **BeeGFS** later (Phase 2) | Start simple; parallel FS only if I/O demands it |
| MPI stack | **OpenMPI 5 + PMIx + UCX** (OpenHPC) | `srun`-launched MPI works across nodes out of the box |
| Accounting | **slurmdbd + MariaDB** day one | Cheap to add now, painful to retrofit |
| Head-node config mgmt | **Ansible** (in git) | The only stateful machine stays reproducible/rebuildable |

## 5. Architecture

### 5.1 Node roles

| Role | Node(s) | Responsibilities |
|------|---------|------------------|
| **Head / login / provisioning** | `HEAD_NODE` (smallest of the 11) | Warewulf server (DHCP/TFTP/HTTP-iPXE + image store), `slurmctld`, `slurmdbd` + MariaDB, Munge key authority, NFS server (`/home`, `/opt/ohpc/pub`, `/scratch`), chrony time source, user login/submit host |
| **Compute** | remaining 10 nodes | PXE-boot the shared image, provisioned thin-on-disk; run `slurmd` + `munged`; mount NFS; local disk exposed as node-local scratch |

For 11 nodes, collapsing head/login/NFS/ctld/db onto one box is correct
(YAGNI). The accepted risk: `HEAD_NODE` is a single point of failure. Mitigation
path (not built day one): relocate `slurmdbd`/NFS to a second node and add a
`slurmctld` backup. Recorded as future work.

### 5.2 Network / PXE

- **Cluster-internal network** on each node's provisioning NIC. Head serves
  **DHCP + TFTP + HTTP (iPXE)**; compute nodes boot from it.
- **Static-by-MAC** addressing so node names map cleanly to IPs, e.g.
  `kvm-node-3 → 10.0.0.13` … `kvm-node-12 → 10.0.0.22` (final scheme set at
  build time). Warewulf keys each node by its provisioning-NIC MAC.
- **Uplink NIC** on `HEAD_NODE` to the campus network for user SSH, registry
  pulls, and package mirrors. Compute nodes reach the internet (for image
  builds / `apptainer pull`) via the head (NAT) only as needed.

### 5.3 Shared storage

- **Phase 1 (build now):** NFS exported from `HEAD_NODE`:
  - `/home` — user accounts + small job I/O
  - `/scratch` — shared job working space
  - `/opt/ohpc/pub` — OpenHPC user-space tools/modules
- **Phase 2 (only if needed):** **BeeGFS** parallel scratch across several
  compute nodes when MPI I/O or dataset size outgrows NFS. Designed-in, not
  built day one.
- **Object storage:** S3/ECR-adjacent access available via the head uplink.

### 5.4 Slurm configuration

- **Partitions:**
  - `compute` (default) — all 10 compute nodes, for array/pipeline jobs.
  - `mpi` — same 10 nodes, tuned for tightly-coupled jobs (`--exclusive`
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
  container chroot → `wwctl container build` → reboot compute nodes. All 10
  update identically. No per-node SSH.
- **Head node:** managed by a small **Ansible playbook** kept in this repo, so
  it is reproducible and rebuildable from git. It is the only stateful machine.
- **Add a 12th+ node:** rack it, register its MAC in Warewulf, PXE boot.
  Hardware failure of a compute node is a non-event (reprovision identically).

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
5. **NFS storage** — *What:* `/home`, `/scratch`, `/opt/ohpc/pub`.
   *Interface:* `/etc/exports` + autofs/fstab in image. *Depends on:* head disk.
6. **Head-node Ansible** — *What:* reproducible build of `HEAD_NODE`.
   *Interface:* `ansible-playbook site.yml`. *Depends on:* fresh Rocky 9 install
   on head.

## 7. Prerequisites / inputs needed before build

- **Node inventory:** per node — CPU model/core count, RAM, local disk size,
  and **provisioning-NIC MAC address**. Used to (a) pick the smallest box as
  `HEAD_NODE`, (b) populate Warewulf MAC mapping, (c) set Slurm node specs.
- **IP plan:** confirm cluster subnet + uplink details.
- **Registry credentials:** AWS ECR access — region, account ID, and auth
  method (IAM role on head vs. access keys) for `aws ecr get-login-password`.
- **User accounts source:** local users vs. campus LDAP/AD for `/home` + Slurm.

## 8. Validation / testing strategy

Per project standards, validate in layers (no "it should work"):

- **Provisioning smoke:** one compute node PXE-boots the image, appears
  `idle` in `sinfo`.
- **Auth/sched integration:** `srun -N1 hostname` succeeds; `sacct` records it.
- **Array job:** submit a multi-task array, confirm scheduling + accounting.
- **MPI job:** `srun -N2 --mpi=pmix ./mpi_hello` runs ranks across two nodes.
- **Container job:** inside an `sbatch` job, authenticate to ECR and
  `apptainer run docker://<acct>.dkr.ecr.<region>.amazonaws.com/<repo>`.
- **Storage:** write from a job to `/scratch` and `/home`, read back on head.
- **Update drill:** add a package to the image, rebuild, reboot one node,
  confirm the package is present — proving the one-image update model.
- **Rebuild drill:** wipe a compute node, PXE-reprovision, confirm it rejoins
  `idle` with no manual steps.

## 9. Out of scope (YAGNI for now)

- HA control plane (backup `slurmctld`, off-head DB/NFS) — path noted, not built.
- BeeGFS parallel filesystem — Phase 2, only if NFS I/O is insufficient.
- enroot/Pyxis — only if requested.
- GPU scheduling — no GPU workload identified; add `gres.conf` later if GPUs
  arrive.
- Migrating the retired Docker Swarm services — they are leaving these nodes.

## 10. Open items to resolve during planning

- Final IP/subnet scheme and VLAN choice for the provisioning network.
- Rocky vs. Alma 9 (functionally equivalent; pick one).
- User identity source (local vs. LDAP/AD).
