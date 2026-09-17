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

The metrics reach `grafana.metabolomics.us` through the existing hive federation via
fry — see the `hive-federation` job in `templates/prometheus.yml.j2`, whose `match[]`
must list both the `lcb-slurm` job and the `lcb_.*` name prefix or the series are
dropped at the federation endpoint.

The expected-daemon inventory in the exporter mirrors `carrot-health`'s
`DefaultProductionInventory` and is kept in step by hand.
