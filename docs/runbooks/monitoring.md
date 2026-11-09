# Monitoring Runbook (Prometheus + Grafana)

Cluster monitoring covers **node health, Slurm, and BeeGFS**. Everything runs on the head
(`kvm-node-12`); exporters run on every node. Design: `docs/superpowers/specs/2026-06-22-cluster-monitoring-design.md`.

## View the dashboards

Grafana binds to the head's **cluster IP `192.168.5.31:3000`** — reachable from any host on the
`192.168.5.0/24` (`.5`) VLAN, and **not** exposed on the campus NIC. Prometheus stays localhost-only.

**From a host on the `.5` VLAN** (any cluster node, or a workstation with a `.5` interface/route):

```
http://192.168.5.31:3000   → log in as admin
```

**From a workstation that only reaches the head over campus** (no `.5` route), use an SSH tunnel:

```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -L 3000:192.168.5.31:3000 -N -f root@128.120.143.172
# open http://localhost:3000 ; tear down: pkill -f 'ssh.*3000:192.168.5.31:3000'
```

- **Login:** user `admin`; password is in the ansible-vault (`vault_grafana_admin_password` in
  `ansible/group_vars/all/vault.yml`). View it on the head:
  `cd /root/cluster/ansible && ansible-vault view group_vars/all/vault.yml | grep grafana`.
  (No vault password? It is recoverable: [vault-recovery.md](vault-recovery.md).)
- **Dashboards** (folder *Cluster*): **Node Exporter Full** (per-node CPU/mem/disk/net), **SLURM
  Dashboard** (node states, partitions, jobs), **BeeGFS Health** (target reachable + consistency).

## Components (all on the head unless noted)

| Service | Port | Notes |
|---|---|---|
| `prometheus` | 127.0.0.1:9090 | scrapes every 15s; TSDB `/var/lib/prometheus`, 30-day retention (local disk, **not** BeeGFS) |
| `grafana-server` | 192.168.5.31:3000 | bound to the cluster IP (reachable on the `.5` VLAN, not campus); datasource + dashboards file-provisioned under `/etc/grafana/provisioning` |
| `prometheus-slurm-exporter` | 9341 | built from source (`/usr/local/src/prometheus-slurm-exporter`) |
| `beegfs-metrics.timer` | — | every 60s runs `/usr/local/bin/beegfs-metrics.sh` → writes node_exporter textfile metrics |
| `cert-expiry-probe.timer` | — | every 6h reads `notAfter` from every certbot lineage → writes node_exporter textfile metrics |
| `denoise-mcp-probe.timer` | — | every 5min POSTs the two MCP calls that answer → writes node_exporter textfile metrics |
| `node_exporter` | 9100 | on **every** node (head, storage, compute) |

## Quick health checks (on the head)

```bash
# all scrape targets up? (expect 11/11: head + 2 storage + 7 compute + slurm)
curl -s localhost:9090/api/v1/targets | python3 -c 'import sys,json;d=json.load(sys.stdin)["data"]["activeTargets"];print(sum(t["health"]=="up" for t in d),"/",len(d),"up")'
# BeeGFS health series
curl -s 'localhost:9090/api/v1/query?query=beegfs_target_reachable'
systemctl status prometheus grafana-server prometheus-slurm-exporter beegfs-metrics.timer
```

## Common operations

- **Add/scrape a new node:** node_exporter is in the `common` role (head/storage) and the Warewulf
  compute image. New compute nodes get it on (re)provision. Update the scrape list in
  `ansible/roles/monitoring/templates/prometheus.yml.j2` (the compute-IP loop) and re-run the
  monitoring role on the head.
- **Compute node_exporter persistence:** baked into the Warewulf image (`scripts/ww-build-image.sh`).
  Running nodes were also installed live; a future image rebuild keeps it across reprovisions.
- **Retention / ports:** change `prometheus_retention`, `*_port`, `node_exporter_version` in
  `ansible/group_vars/all/main.yml` and re-run the monitoring role.
- **BeeGFS metric source:** `beegfs-metrics.sh` parses `beegfs-ctl --listtargets --state`; it uses
  `timeout` so it never hangs if mgmtd/targets are down (during an outage the series simply drop).

## Deploy / re-deploy

The `monitoring` role is wired into the head play in `site.yml`. To (re)apply without re-rendering
the head's PXE/dnsmasq config, a scoped play covering `common` (node_exporter) + `monitoring` is the
low-risk path (see git history / the storage-tier runbooks for the bundle-to-head workflow).

> **Storage firewall:** node_exporter `:9100` is opened on the storage nodes by the **storage** role
> (`ansible/roles/storage/tasks/main.yml`). If you deploy monitoring via a scoped play that omits the
> storage role, open `9100/tcp` on the storage firewalld manually or run the storage role.

## Postgres storage, bloat and index usage

Dashboard: **Infrastructure → PostgreSQL — Storage, Bloat & Index Usage** (`postgres-storage`).

The stock postgres_exporter collectors expose nothing below database level — the only size
metric is `pg_database_size_bytes`. That blind spot is not theoretical: on carrot-prod a table
went from 0 to 2 TB in ten days, and a 355 GB index sat at 3 lifetime scans (and a 228 GB one at
zero), none of it visible anywhere. `pg_storage_table_*` and `pg_storage_index_*` close that gap.

**The exporters run here, on the head node, not on the database hosts — by design.** This
repo's Ansible is scoped to the cluster: whiteale and its nodes. The database hosts (hazy,
radler) are scrape and query targets, never managed hosts, and they should not be added to the
inventory. Do not "fix" this later by moving the exporter onto hazy; pulling the metrics over
the network from a host this repo already owns *is* the design.

These instances run with `--disable-default-metrics`, so they publish *only* the custom queries
and never duplicate a series the `postgres` scrape job already collects. The `instance` label
names the **database** host, so both jobs line up.

The trade-off worth remembering: the exporter is remote from its database, so a network or
pgbouncer problem surfaces as *missing metrics* rather than as a down target. If a panel goes
blank, check `systemctl status postgres-storage-exporter@<host>` and its journal before
suspecting the database.

**Cardinality is bounded on purpose.** carrot-prod has 835 tables and 5,113 indexes; exporting
all of them is ~37,000 series for almost no signal. `pg_storage_min_bytes` (default 1 GiB) keeps
~278 tables and ~545 indexes. Under cardinality pressure raise the floor — do not drop the
queries.

### One-time database setup

Each target needs a read-only login. This is **not** done by Ansible (the playbook has no
database credentials of its own, and creating roles on a production database should be a
deliberate act). Run once per host, then put the password in `vault_postgres_storage_password`:

```sql
CREATE ROLE grafana_ro LOGIN PASSWORD 'CHANGE-ME';
GRANT pg_monitor TO grafana_ro;          -- pg_stat_*/pg_class visibility, nothing else
```

`pg_monitor` is sufficient: both queries only read `pg_class`, `pg_namespace`,
`pg_stat_user_tables` and `pg_stat_user_indexes`. No table data is ever selected.

### Reading the index panel

Size against scans. A large index with a scan count near zero is disk and write amplification
bought for nothing. Two caveats: scan counters reset when statistics are reset, and a genuinely
new index has not had time to be used — check the table's age before concluding an index is dead.

## Certificate expiry

Certificates are monitored from the certificate, not from certbot. `cert-expiry-probe.py`
reads `openssl x509 -enddate` for every lineage in `/etc/letsencrypt/live` and writes
textfile metrics; `cert-expiry-alerts.yml` turns them into three disjoint tiers so one
ageing certificate is one alert, never three:

| Alert | Condition | Severity |
|---|---|---|
| `CertExpired` | `cert_expiry_days < 0` | critical |
| `CertExpiryCritical` | under `cert_expiry_crit_days` (14) and not yet expired, 1h | critical |
| `CertExpirySoon` | under `cert_expiry_warn_days` (21), at or above 14, 12h | warning |
| `CertLineageMissing` | a required lineage has no `cert.pem`, 24h | warning |
| `CertUnreadable` | `openssl` could not read a lineage, 6h | warning |
| `CertExpiryProbeNotRunning` / `CertExpiryProbeStale` | no series at all for 24h / reading older than a day | warning |

Why this exists when certbot has its own renewal timer: a lineage whose **authenticator**
cannot work reports success every single run. The `--standalone` lineages on this head
were exactly that (an unprivileged certbot cannot bind `:80`), and the certificate kept
serving and validating right up to the day it stopped. `certbot renew --dry-run` asks the
renewal machinery whether it is happy; days-remaining asks the certificate.

```bash
# what the probe sees, in the same words the alert uses
systemctl start cert-expiry-probe.service && journalctl -u cert-expiry-probe.service -n 20 --no-pager
grep cert_expiry_days /var/lib/node_exporter/textfile_collector/cert_expiry.prom
# firing / pending expiry rules
curl -s localhost:9090/api/v1/alerts | python3 -c 'import sys,json;[print(a["labels"]["cert"], a["state"], a["alertName"]) for a in json.load(sys.stdin)["data"]["alerts"] if a["labels"].get("service")=="tls"]'
certbot certificates
```

Two details that are easy to get wrong when changing this:

- `/etc/letsencrypt/live` **and** `archive` are `0700 certbot:certbot`. The probe runs as the
  dedicated `cert-expiry-probe` user, which is a member of the `certbot` group so it can read
  the lineages. Do not "fix" a permission failure by loosening those directories or running
  the unit as root; add the reader group (`cert_expiry_probe_reader_group`) to the unit instead.
- Thresholds live in three places that are edited at different times: the static rules file,
  `cert_expiry_warn_days` / `cert_expiry_crit_days` in `group_vars/all/main.yml` (which the unit
  passes to the probe), and the probe's argparse defaults. `scripts/test-cert-expiry-alerts.sh`
  fails if they disagree, and checks that every metric an expression selects is still emitted
  and that the rules file is still in Prometheus' `rule_files`.

A new certificate is monitored automatically if it is added to `certbot_dns_certs` or
`certbot_webroot_lineages` in `ansible/roles/certbot/defaults/main.yml` — the required list is
derived from those two. Issuing one by hand outside those lists is invisible to the monitor
until it is added.

Nothing routes these alerts yet: there is no Alertmanager (see follow-ups), so until one exists
they are read from `/api/v1/alerts` above, the same as the Denoise MCP alerts.

## Not yet configured (follow-ups)

- **Alerting:** no Alertmanager yet — dashboards only. Adding Alertmanager + a channel (email/Slack)
  is a planned follow-up.
- **Download checksums:** the node_exporter binary and Grafana community dashboards are fetched without
  pinned checksums (trusted sources); pin them for supply-chain hardening if desired.
