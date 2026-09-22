# hive-side collectors

These files run on **hive**, which is not in this inventory and is not managed by
Ansible. They live here so the source is under version control rather than only on
quobyte; deploying them is a manual copy.

## lcb-slurm-exporter

Polls `squeue` and `sacct` for the LC-BinBase job families and serves Prometheus
metrics on `127.0.0.1:29898`. It is a sibling of `iw-slurm-exporter` and is started
by the same job, so it shares the fate of the hive fleet Prometheus.

Deploy:

```bash
scp lcb-slurm-exporter hive:/quobyte/metabolomicsgrp/it/llm/bin/lcb-slurm-exporter
ssh hive chmod 755 /quobyte/metabolomicsgrp/it/llm/bin/lcb-slurm-exporter
```

It is wired into `$L/monitoring/bin/prometheus.sbatch` (a `start_lcb_exporter`
function, plus the shutdown and supervision lists) and scraped by
`$L/monitoring/prometheus.yml` as job `lcb-slurm`. After editing that config,
regenerate the runtime copy and reload:

```bash
sed 's/__PORT__/29090/' prometheus.yml > prometheus.runtime.yml
curl -X POST http://<node>:29090/-/reload
```

The metrics reach `grafana.metabolomics.us` by **push**: hive's Prometheus
`remote_write`s them to `https://grafana.metabolomics.us/hive-remote-write`
(see below). Its `write_relabel_configs` keep-filter must list both the
`lcb-slurm` job and the `lcb_.*` name prefix or the series are never sent.

The expected-daemon inventory in the exporter mirrors `carrot-health`'s
`DefaultProductionInventory` and is kept in step by hand.

## remote_write to whiteale (replaces the fry federation tunnel)

Until 2026-09-21 whiteale scraped hive through fry: fry held an SSH tunnel to
hive's Prometheus and re-resolved it every few seconds, which made ~100 SSH
attempts an hour whenever hive refused them and helped trip the Slurm gateway's
rate limit. Now hive pushes instead.

**Apply with one command from bender** (it has `gw@hive` access and sudo on whiteale):

```bash
bash ansible/roles/monitoring/files/hive/apply-remote-write.sh --check   # read-only
bash ansible/roles/monitoring/files/hive/apply-remote-write.sh
```

It reads the token from the vault, then does everything below in **one** ssh
session to hive (never retrying, because hive rate-limits SSH), and reports samples
sent and failed. The manual equivalent:

```bash
L=/quobyte/metabolomicsgrp/it/llm
install -d -m 0700 $L/monitoring/secrets
# the value of vault_hive_remote_write_token on whiteale:
#   sudo ansible-vault view /root/cluster/ansible/group_vars/all/vault.yml | grep hive_remote_write
( umask 077; printf %s "$TOKEN" > $L/monitoring/secrets/remote-write-token )
cat remote_write.yml >> $L/monitoring/prometheus.yml      # once
sed 's/__PORT__/29090/' $L/monitoring/prometheus.yml > $L/monitoring/prometheus.runtime.yml
curl -X POST http://<node>:29090/-/reload
```

Verify from hive: `curl -s http://<node>:29090/api/v1/query?query=prometheus_remote_storage_samples_total`
climbing, and `prometheus_remote_storage_samples_failed_total` flat. From
whiteale: `up{job="iw-slurm"}` has fresh samples. A 401 in hive's log means the
token file does not match the vault.
