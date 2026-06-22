# Cluster Monitoring — Design (Prometheus + Grafana)

**Status:** approved design (2026-06-22)
**Goal:** Continuous visibility into **node health, Slurm, and BeeGFS** for the Fiehnlab cluster
(1 head `kvm-node-12`, 2 storage `kvm-node-10/11`, 7 compute `kvm-node-1,3,4,5,6,8,9`), with low
setup/maintenance cost and no new exposure on the campus network.

## Decisions (locked)

| Decision | Choice | Rationale |
|---|---|---|
| Stack | Prometheus + Grafana + exporters | One TSDB + one UI covers all three domains; prebuilt dashboards; HPC-standard. |
| Deployment | **Native rpm + systemd** (Ansible-managed) | Head uses apptainer (no container daemon); rpms are simplest/most robust; node_exporter is a single binary, trivial in the Warewulf image. |
| Grafana access | **SSH tunnel** (`ssh -L 3000:localhost:3000`) | Grafana binds to localhost only → zero exposed ports, no campus exposure, no firewall change. |
| Alerting | **Deferred** (dashboards first) | Get visibility now; add Alertmanager + a channel as a follow-up once baselines are known. |
| Retention | 30 days, head **local disk** (`/var/lib/prometheus`) | Monitoring must not depend on BeeGFS (the thing it monitors). |

## Architecture

```
 compute (x7, Warewulf)        storage (x2)            head (kvm-node-12)
 ┌───────────────┐            ┌───────────────┐       ┌──────────────────────────────┐
 │ node_exporter │            │ node_exporter │       │ node_exporter (+textfile dir) │
 │   :9100       │            │   :9100       │       │ prometheus-slurm-exporter     │
 └──────┬────────┘            └──────┬────────┘       │ beegfs textfile timer ────────┼─→ writes .prom
        │  scrape (.5 fabric)        │                │ Prometheus :9090 (local TSDB) │
        └────────────────────────────┴───────────────┤ Grafana :3000 (localhost only)│
                                                       └──────────────┬───────────────┘
                                                                      │ SSH tunnel
                                                              workstation browser
```

Single Prometheus + Grafana on the head scrape lightweight exporters across the `192.168.5.0/24`
fabric. The head's cluster NIC (`ens1f1`) is already in the firewalld `trusted` zone; compute nodes
run no firewall; storage nodes need `:9100` opened.

## Components

### 1. node_exporter — node health (all 10 nodes)
- Package: `golang-github-prometheus-node-exporter` (EPEL) — single static binary; **fallback:** the
  upstream static release binary installed to `/usr/local/bin` with a unit file, if the rpm is absent.
- Listens `:9100`. Default collectors cover CPU, load, memory, swap, filesystem usage, disk IO,
  network, uptime, and the **textfile** collector (`--collector.textfile.directory=/var/lib/node_exporter/textfile_collector`).
- Placement: head + storage via the `common` role; compute via `scripts/ww-build-image.sh` (install +
  enable in the image). Firewalld `:9100/tcp` opened on storage; head trusted; compute no firewall.

### 2. prometheus-slurm-exporter — Slurm health (head only)
- Exposes Slurm metrics from `sinfo`/`squeue`: node states (idle/allocated/**down**/**drain**/mixed),
  per-partition CPU utilization, jobs pending/running/held, and scheduler stats.
- Package availability is uncertain on EL9 → **plan must confirm** rpm vs. the upstream
  (`vpenso/prometheus-slurm-exporter`) static binary release; binary + unit-file fallback is acceptable.
- Listens on a local port (e.g. `:8080`/`:9341`); scraped by Prometheus on the head.

### 3. BeeGFS health — textfile collector (head only, no new daemon)
- A systemd `oneshot` service + timer (every ~60s) runs as a script that emits Prometheus-format
  metrics into `/var/lib/node_exporter/textfile_collector/beegfs.prom`, read by the head's node_exporter:
  - `beegfs_target_reachable{nodetype,target,node}` (1=online,0=offline) and a consistency gauge
    (good/needs-resync/resyncing) from `beegfs-ctl --listtargets --nodetype=storage|meta --state`.
  - `beegfs_target_free_bytes` / capacity from `beegfs-ctl --listtargets --spaceinfo` (or `--longnodes`).
  - `beegfs_mirror_group` membership from `beegfs-ctl --listmirrorgroups`.
- The script reads `sysMgmtdHost`/`connAuthFile` from `/etc/beegfs/beegfs-client.conf` (head is a client).
  Atomic write (`.prom.$$` → `mv`) so node_exporter never reads a partial file.

### 4. Prometheus (head)
- Package: `golang-github-prometheus` (EPEL). Listens `:9090` (cluster/localhost; not campus).
- TSDB at `/var/lib/prometheus` on the head's **local** disk; `--storage.tsdb.retention.time=30d`.
- Scrape config (15s): static targets for all node_exporters (head, 2 storage, 7 compute by IP) and the
  slurm-exporter. Compute target IPs map `kvm-node-N → 192.168.5.(19+N)`.

### 5. Grafana (head)
- Package: `grafana` (Grafana repo or EPEL). Binds **`127.0.0.1:3000`** (`http_addr = 127.0.0.1`).
- File-provisioned: Prometheus datasource + dashboards (Node Exporter Full, a Slurm dashboard, a BeeGFS
  dashboard/panel). Admin password from ansible-vault (not default).
- Access: `ssh -L 3000:localhost:3000 root@128.120.143.172` then `http://localhost:3000`.

## What is monitored

- **Nodes:** CPU/load, memory/swap, root + `/localscratch` + `/mnt/beegfs` fill, disk IO, network,
  uptime, per-node up/down (Prometheus `up`).
- **Slurm:** node states (idle/alloc/down/drain), partition utilization, pending/running jobs.
- **BeeGFS:** per-target reachability + consistency (good/needs-resync/resyncing), free capacity,
  buddy-mirror group health, plus mgmtd/meta/storage process `up` via node_exporter on those hosts.

## Ansible / file layout

| File | Change |
|---|---|
| `ansible/roles/common/tasks/main.yml` | install + enable `node_exporter` (+textfile dir) on head/storage |
| `ansible/roles/storage/tasks/main.yml` | open `:9100/tcp` in firewalld (alongside the BeeGFS ports) |
| `ansible/roles/monitoring/` (**new**) | Prometheus, Grafana, slurm-exporter, BeeGFS textfile timer, provisioning; applied to the head |
| `ansible/site.yml` | add `monitoring` role to the head play |
| `ansible/group_vars/all/main.yml` | `monitoring_*` vars (retention, ports, scrape list source); vaulted Grafana admin pw |
| `scripts/ww-build-image.sh` | install + enable `node_exporter` in the compute image; open nothing (no fw) |

Compute scrape targets derive from the inventory/Warewulf node list; the head play templates the
Prometheus scrape config from `groups` + the known compute IP scheme.

## Non-goals (YAGNI)

- No Alertmanager / paging in this iteration (separate follow-up; channel TBD).
- No long-term/remote storage (Thanos/Cortex) — 30d local is enough for a 10-node cluster.
- No monitoring-tier HA — head-only is acceptable (head down ⇒ control plane down anyway).
- No per-job profiling (e.g. cgroup/job exporters) — node + scheduler + FS health only.

## Verification (exit criteria)

1. `node_exporter` reachable (`curl :9100/metrics`) on head, both storage, all 7 compute.
2. Prometheus `/targets` shows every target **UP** (10 node_exporters + slurm-exporter).
3. slurm-exporter metrics present and consistent with `sinfo`; draining a test node reflects within a scrape.
4. `beegfs.prom` present; metrics match `beegfs-ctl --listtargets --state` (flip a target offline in a
   controlled test → metric goes 0, returns to 1 + consistency good after resync).
5. Grafana reachable via SSH tunnel; all three dashboards render with live data.
6. Idempotent: re-running `site.yml` (head + common) yields `failed=0` and no spurious restarts.

## Risks / notes

- **slurm-exporter packaging** is the main unknown — confirm early; binary fallback documented.
- Adding `node_exporter` to `common` means it also installs on storage during normal runs — fine.
- Running the head play re-renders dnsmasq, but `ksinstall` is now gated behind `pxe_install` (default
  off), so this is safe.
- The BeeGFS textfile script must tolerate mgmtd/targets being down (emit `0`/last-known, never hang) so
  monitoring stays up during an outage.
