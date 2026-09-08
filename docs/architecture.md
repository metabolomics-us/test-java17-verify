# Cluster Architecture — How the Technologies Stack & Interact

Visual companion to the design spec
(`docs/superpowers/specs/2026-06-03-slurm-cluster-design.md`) and the
implementation plan (`docs/superpowers/plans/2026-06-04-slurm-cluster-implementation.md`).
All diagrams are Mermaid — they render inline on GitHub.

- [1. Physical & network topology](#1-physical--network-topology)
- [2. Software stack per node role](#2-software-stack-per-node-role)
- [3. Provisioning & boot flow (Warewulf)](#3-provisioning--boot-flow-warewulf)
- [4. Shared storage — BeeGFS HA](#4-shared-storage--beegfs-ha)
- [5. Scheduling & control plane (Slurm)](#5-scheduling--control-plane-slurm)
- [6. The one-image maintenance model](#6-the-one-image-maintenance-model)
- [7. Config management split](#7-config-management-split)

---

## 1. Physical & network topology

Two networks: the existing **`192.168.5.0/24`** cluster fabric (untagged, 10G on the
data-plane nodes) and the **campus VLAN** reached through the head node's `ens1f0`
uplink (`128.120.143.172/24`). The subnet's DHCP/gateway/DNS is the `192.168.5.1`
router (not ours); the head runs **proxyDHCP** (boot info only) on `ens1f1` so PXE
works without controlling that DHCP server.

> **Correction 2026-06-09:** the head (`kvm-node-12`) has a 2-port 10G i40e add-in
> card that the original inventory missed (only the onboard I350 ports were seen under
> the old Ubuntu). `ens1f0` is the campus uplink and `ens1f1` is the cluster-fabric
> interface; onboard `eno1`/`eno2` (1G) are disabled. See also design spec §4 and §5.2.

```mermaid
flowchart TB
  internet["Internet · AWS ECR<br/>(container images, package mirrors)"]
  campus["Campus VLAN<br/>128.120.143.0/24"]
  gw["Existing gateway<br/>(compute default egress)"]

  subgraph cluster["Cluster network — 192.168.5.0/24 · untagged · 10G data plane"]
    direction TB
    head["<b>kvm-node-12 — HEAD / login</b><br/>2× 10G i40e (ens1f1 → cluster fabric · ens1f0 → campus uplink 128.120.143.172)<br/>1G eno1/eno2 disabled · HW RAID · nmstate-managed<br/>Warewulf · slurmctld · slurmdbd + MariaDB<br/>munge authority · beegfs-mgmtd · chrony source"]
    subgraph storage["Storage tier — dedicated, HA"]
      direction LR
      s10["<b>kvm-node-10</b><br/>R308 · 1TB NVMe · dual 10G<br/>beegfs-meta + beegfs-storage"]
      s11["<b>kvm-node-11</b><br/>R308 · 1TB NVMe · dual 10G<br/>beegfs-meta + beegfs-storage"]
      secl["<b>eclipse</b><br/>SC846 · 23×9TB SAS JBOD · mdadm RAID6 ×2 (11+1, 10+1)<br/>beegfs-storage ONLY (no meta, no buddy mirror)<br/>Bulk pool — RAID6 protects single-disk failure; NO cross-node redundancy"]
    end
    compute["<b>8× COMPUTE</b><br/>kvm-node-1,3,4,5,6,7,8 (HP G7)  +  kvm-node-9 (fat: 252GB RAM, 3.6TB SSD)<br/>slurmd · munge · Apptainer · BeeGFS client · CVMFS (autofs)"]
  end

  internet --- campus
  campus -->|"ens1f0 uplink (10G): SSH in · ECR pulls · mirrors"| head
  head -.->|"NAT — fallback only"| gw
  compute -->|"default route"| gw
  s10 <-->|"buddy mirror (no SPOF for data)"| s11
  head -. "PXE: proxyDHCP boot + TFTP + HTTP/iPXE" .-> compute
  gw -. "DHCP: reserved IP/gw/DNS (node-N→.19+N)" .-> compute
  compute -->|"BeeGFS client mounts"| storage
  head -->|"beegfs-mgmtd registry"| storage
```

---

## 2. Software stack per node role

Each role is a vertical stack — top = workload, bottom = bare metal. The compute
stack is **one golden image**; the head and storage stacks are **Ansible-managed**.

```mermaid
flowchart TB
  subgraph H["HEAD — kvm-node-12 (stateful, Ansible)"]
    direction TB
    h1["Warewulf 4 · Slurm control · BeeGFS mgmtd · ECR/Apptainer login · Prometheus + Grafana"]
    h2["slurmctld · slurmdbd → MariaDB · munge (key authority) · chrony server"]
    h3["dnsmasq proxyDHCP · TFTP (iPXE) · warewulfd HTTP image store"]
    h4["Rocky Linux 9 (kickstart install on HW RAID)"]
    h5["Bare metal · 2× 10G i40e (ens1f0 campus uplink · ens1f1 cluster fabric) · 1G eno1/eno2 disabled · HW RAID + NVMe"]
    h1 --> h2 --> h3 --> h4 --> h5
  end

  subgraph C["COMPUTE — 8 nodes (stateless, golden image)"]
    direction TB
    c1["User jobs · MPI ranks · Apptainer (docker://ECR) · CVMFS modules (autofs)"]
    c2["OpenMPI 5 + PMIx + UCX · Lmod<br/>(loaded from shared /opt/ohpc/pub via BeeGFS + CVMFS hpc.ucdavis.edu)"]
    c3["slurmd (configless → head) · munge · cgroups enforcement"]
    c4["BeeGFS client (kmod baked in) · chrony client"]
    c5["Rocky 9 golden image — tmpfs root (OpenHPC chroot)"]
    c6["Local NVMe → 16GiB swap + /localscratch · 10G PXE NIC"]
    c1 --> c2 --> c3 --> c4 --> c5 --> c6
  end

  subgraph S["STORAGE — kvm-node-10/11 (stateful, Ansible)"]
    direction TB
    s1["beegfs-meta + beegfs-storage (buddy-mirrored pair)"]
    s2["BeeGFS client · chrony client · munge-independent (own connauth)"]
    s3["XFS storage target + ext4 metadata target"]
    s4["Rocky Linux 9 (kickstart install)"]
    s5["Bare metal · 1TB NVMe · dual 10G (X540)"]
    s1 --> s2 --> s3 --> s4 --> s5
  end
```

**Cross-cutting glue (every node):** `munge` shared-secret auth (head + compute),
`chrony` time sync to the head (Munge requires tight clocks), and the BeeGFS
`connauthfile` secret (all BeeGFS services).

---

## 3. Provisioning & boot flow (Warewulf)

A compute node holds **no persistent OS** — it PXE-boots the one image every time.
`slurmd` is **configless**: it fetches `slurm.conf` / `cgroup.conf` /
`job_container.conf` from `slurmctld` at startup.

```mermaid
sequenceDiagram
    participant N as Compute node (bare metal)
    participant R as 192.168.5.1 router (DHCP, not ours)
    participant D as Head — dnsmasq proxyDHCP
    participant T as Head — TFTP / iPXE
    participant W as Head — warewulfd (image + overlays)
    participant CT as Head — slurmctld
    participant B as Storage — BeeGFS

    N->>R: PXE DHCPDISCOVER (burned-in MAC)
    R-->>N: reserved IP 192.168.5.(19+N) + gateway + DNS (no bootfile)
    N->>D: PXE request (option 60 PXEClient)
    D-->>N: boot info only — next-server + iPXE filename (no IP)
    N->>T: fetch iPXE bootloader (undionly.kpxe)
    N->>W: iPXE chainloads → fetch golden image (tmpfs root) + node overlay
    Note over N: ignition lays down swap + /localscratch on local NVMe
    N->>N: boot Rocky 9 in RAM · start munge, chrony, beegfs-client
    N->>CT: slurmd --conf-server HEAD → pull slurm.conf et al.
    N->>B: mount /home /scratch /opt/ohpc/pub
    CT-->>N: node registered → appears "idle" in sinfo
```

---

## 4. Shared storage — BeeGFS HA

One namespace serves `/home`, `/scratch`, and `/opt/ohpc/pub`. **Buddy mirroring**
across the two storage nodes means losing a whole node keeps the filesystem online. A
second, separate **storage pool** (`bulk`, on `eclipse`) adds bulk capacity with a different
redundancy model: local mdadm RAID6 per node instead of cross-node mirroring — see the note
below the diagram.

```mermaid
flowchart TB
  mgmtd["beegfs-mgmtd<br/>(registry / management)<br/>on HEAD — lightweight"]

  subgraph mirror["Default storage pool — buddy-mirrored"]
    direction LR
    subgraph n10["kvm-node-10"]
      m10["beegfs-meta #1"]
      st10["beegfs-storage #101"]
    end
    subgraph n11["kvm-node-11"]
      m11["beegfs-meta #2"]
      st11["beegfs-storage #201"]
    end
    m10 <-->|"meta buddy group"| m11
    st10 <-->|"storage buddy group<br/>(files stripe + replicate)"| st11
  end

  subgraph bulk["'bulk' storage pool — unmirrored"]
    direction LR
    subgraph secl2["eclipse"]
      b1["beegfs-storage #301<br/>(mdadm RAID6, 11+1)"]
      b2["beegfs-storage #302<br/>(mdadm RAID6, 10+1)"]
    end
  end

  clients["BeeGFS clients<br/>(all 8 compute + head)<br/>kmod baked into the image"]

  mgmtd -. "registers targets" .-> mirror
  mgmtd -. "registers targets" .-> bulk
  clients -->|"single mount → /mnt/beegfs<br/>bind: /home /scratch /opt/ohpc/pub"| mirror
  clients -->|"explicit pool mount →<br/>/mnt/beegfs/bulk"| bulk

  note["Default pool — throughput: files stripe across both targets (parallel BW)<br/>Default pool — capacity: ~1TB usable mirrored day one · grows additively, no migration<br/>Bulk pool — no cross-node redundancy: RAID6 survives a disk failure, not a node failure<br/>Per-job fast scratch stays node-local at /localscratch"]
  mirror -.- note
  bulk -.- note
```

---

## 5. Scheduling & control plane (Slurm)

`slurmctld` schedules; `slurmdbd` + MariaDB record accounting from day one; `munge`
authenticates every RPC. Three overlapping partitions target different hardware, and
two further partitions exist only to carry production's partition names.

```mermaid
flowchart TB
  user["User on head (login/submit)"]

  subgraph ctl["Control plane — HEAD (kvm-node-12)"]
    direction TB
    ctld["slurmctld (scheduler)"]
    dbd["slurmdbd → MariaDB<br/>(accounting · sacctmgr)"]
    munge["munge (shared-secret auth)"]
    ctld <--> dbd
    ctld --- munge
  end

  subgraph parts["Partitions (overlap intentional)"]
    direction TB
    pc["<b>compute</b> (default)<br/>all 8 nodes · MaxTime=30d · array/pipeline jobs"]
    pm["<b>mpi</b><br/>7 identical G7 · --exclusive · MaxTime=30d · tightly-coupled"]
    pb["<b>bigmem</b><br/>kvm-node-9 only · 252GB RAM jobs"]
    pn["<b>high</b> / <b>low</b><br/>name-compatibility with hive · same nodes<br/>aliases, not capacity equivalents"]
  end

  nodes["slurmd on each compute node<br/>cgroups (cores/mem) · PMIx launch · job_container/tmpfs"]

  user -->|"sbatch / srun"| ctld
  ctld -->|"munge-authenticated dispatch"| nodes
  ctld --- parts
  parts --- nodes
  nodes -->|"job records"| dbd
```

---

## 6. The one-image maintenance model

The payoff: **manage one OS image, not eleven machines.**

```mermaid
flowchart LR
  edit["Edit the ONE Warewulf<br/>container chroot<br/>(dnf install / update)"]
  build["wwctl image build"]
  reboot["scontrol reboot<br/>nextstate=resume"]
  fleet["All 8 compute nodes<br/>come back identical"]
  edit --> build --> reboot --> fleet

  ans["Ansible playbook<br/>(site.yml in git)"]
  stateful["3 stateful nodes<br/>head + 2 storage<br/>reproducible / rebuildable"]
  ans --> stateful

  addnode["Rack new node →<br/>register MAC → PXE"]
  joins["Joins as compute<br/>(a non-event)"]
  addnode --> joins
```

| Operation | Mechanism | Per-node SSH? |
|-----------|-----------|---------------|
| Patch/add software to compute | edit image → `wwctl image build` → reboot | No |
| Change head/storage config | `ansible-playbook site.yml` (in git) | No (Ansible) |
| Add a compute node | register MAC in Warewulf → PXE boot | No |
| Add storage capacity | Ansible + BeeGFS target add → rebalance | No |
| Compute node hardware failure | reprovision identically (cattle, not pets) | No |

---

## 7. Config management split

Two regimes, by node statefulness:

```mermaid
flowchart TB
  subgraph git["This git repo"]
    direction LR
    ans["ansible/ — roles: common · head · storage"]
    img["scripts/ww-build-image.sh — golden image"]
    reg["scripts/ww-register-nodes.sh — MAC→node map"]
    ks["provision/kickstart/ — Rocky 9 installers<br/>(%pre --erroronfail MAC guard)"]
  end

  guard{"%pre guard:<br/>expected NIC MAC<br/>present on this box?"}

  ans -->|"declarative, idempotent"| stateful["HEAD + 2 STORAGE<br/>(stateful, persistent OS)"]
  ks -->|"boot installer"| guard
  guard -->|"yes → first OS install"| stateful
  guard -->|"no → ABORT before clearpart<br/>(wrong box not wiped)"| abort["Install halted"]
  img -->|"one chroot → all"| computeimg["COMPUTE golden image"]
  reg -->|"PXE identity (MAC allowlist)"| computenodes["8 COMPUTE nodes<br/>(stateless, image-booted)"]
  computeimg --> computenodes

  style guard fill:#FCF3CF,stroke:#B7950B
  style abort fill:#F5B7B1,stroke:#943126
```

**Rule of thumb:** stateful nodes are **Ansible** (3 machines kept reproducible);
compute nodes are **Warewulf** (one image, booted N times). Secrets
(`vault_slurmdbd_db_password`, `vault_beegfs_conn_auth`) live in an
ansible-vault file; the munge key and BeeGFS connauth are distributed into the
image at build time.

**Safety net:** each kickstart's `%pre --erroronfail` guard checks the expected
provisioning-NIC MAC is present and **halts the install before any `clearpart`**
if it isn't — a wrong-chassis boot refuses to wipe rather than nuking it. The
compute side's guarantee is at the **warewulfd layer**: the head runs proxyDHCP
(boot info only, coexisting with the `192.168.5.1` DHCP server we don't control),
and only **registered MACs** receive a node profile/image from warewulfd — an
unknown machine that PXE-boots gets iPXE but no image.

**Lifecycle and repair automation:** declarative state (site.yml) establishes
the initial cluster. Imperative lifecycle/repair tasks (add/remove nodes, reprovision, health checks, drift detection) live in `ansible/playbooks/` and are run on-demand from a workstation or the head node. The from-scratch procedure is documented in `docs/runbooks/tutorial/`.
