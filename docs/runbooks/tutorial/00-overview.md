# Tutorial: Build the Fiehnlab Slurm Cluster from Scratch

This nine-part tutorial walks you through building the entire cluster from bare metal to a
validated, production-ready state. It complements the reference documentation in
`docs/architecture.md`; read that first to understand the topology before touching hardware.

> **Single-page guide:** all nine steps are also rendered as one navigable HTML page at
> [`docs/install-guide.html`](../../install-guide.html) — open it in a browser for the full
> installation guide. Regenerate it after editing any step with
> `python3 scripts/build-install-guide.py`.

## Target topology

| Node | Hostname | Fabric IP | Role |
|------|----------|-----------|------|
| kvm-node-12 | head | 192.168.5.31 | Head / login / Warewulf / Slurm control |
| kvm-node-10 | storage-1 | 192.168.5.29 | BeeGFS meta + storage (buddy pair) |
| kvm-node-11 | storage-2 | 192.168.5.30 | BeeGFS meta + storage (buddy pair) |
| kvm-node-1 | compute | 192.168.5.20 | HP G7 compute |
| kvm-node-3 | compute | 192.168.5.22 | HP G7 compute |
| kvm-node-4 | compute | 192.168.5.23 | HP G7 compute |
| kvm-node-5 | compute | 192.168.5.24 | HP G7 compute |
| kvm-node-6 | compute | 192.168.5.25 | HP G7 compute |
| kvm-node-7 | compute | 192.168.5.26 | HP G7 compute |
| kvm-node-8 | compute | 192.168.5.27 | HP G7 compute |
| kvm-node-9 | compute | 192.168.5.28 | Fat compute: 252 GB RAM, 3.6 TB SSD |
| eclipse | bulk-storage | 192.168.5.160 | BeeGFS storage-only, JBOD + mdadm RAID6, unmirrored (day-2 addition) |

The IP scheme is: node-N → `192.168.5.(19+N)`. The `192.168.5.1` router owns DHCP,
gateway, and DNS for the fabric — we co-exist with it via proxyDHCP on the head.
The head's campus uplink is `128.120.143.172` (ens1f0).

> **`eclipse` is not part of this from-scratch build.** The eleven nodes above are the base
> target topology this tutorial provisions end to end. `eclipse` is a bulk-capacity storage
> node added afterward via the add-a-node path — see the worked example in `07-lifecycle.md`.

## Two-phase control model

**Phase 0 — workstation is the control node.**
You run `bootstrap/install-head.sh` from your workstation to OS-install the head over IPMI,
then `bootstrap/handoff.sh` to clone the repo and install Ansible on the freshly-installed head.
Your workstation needs VLAN 40 network access to reach the BMC subnet (`192.168.40.0/24`).

**Phase 1 — head is the control node.**
Once the repo is at `/root/cluster` on the head, all Ansible is run from there.
Compute nodes are stateless (Warewulf PXE image); storage nodes are stateful (Ansible).

## What you need before starting

- Workstation with VLAN 40 access to `192.168.40.0/24` (IPMI/BMC subnet).
- Rocky Linux 9 DVD ISO accessible from the workstation.
- IPMI credentials for `192.168.40.31` (head BMC) — prompted at runtime, never stored.
- Ansible vault password for `ansible/group_vars/all/vault.yml` — stored in `~/.fiehnlab-vault-pass`.
- SSH key pair that is listed in `group_vars/all/main.yml` → `root_ssh_pubkeys`.

See `01-prerequisites.md` for the full workstation tooling checklist, then proceed
in order through steps 02–08.

## Tutorial steps

| Step | File | Where to run |
|------|------|--------------|
| 01 | 01-prerequisites.md | workstation |
| 02 | 02-bootstrap-head.md | workstation |
| 03 | 03-converge.md | head |
| 04 | 04-provision-storage.md | head + workstation |
| 05 | 05-provision-compute.md | workstation + head |
| 06 | 06-validate.md | head |
| 07 | 07-lifecycle.md | reference |
| 08 | 08-repair.md | head / workstation |

## Reference documentation

- `docs/architecture.md` — full topology, provisioning flow, software stacks, and design rationale.
- `docs/runbooks/preflight.md` — physical-layer checklist with all captured MACs and NIC roles.
- `docs/runbooks/operations.md` — day-2 operations reference.
- `docs/runbooks/monitoring.md` — Prometheus + Grafana access.
- `docs/runbooks/drills.md` — validation drill procedures and results log.
