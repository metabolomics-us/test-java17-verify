# Hive Go gateway monitoring retirement — 2026-10-22

The `iw-gateway` scrape described an intentionally disabled Go gateway. It is
retired from the active target list; its historical series and TSDB remain.
The Rust `iw-gateway-rust` autoscaler and `iw-workers` targets remain independent.
Their metrics do not replace the former Go gateway's request/per-model metrics.
Missing full Hive gateway telemetry must stay Unknown rather than become zero.

Evidence collected on Hive login1 before retirement:

- All four old Go fleet cron entries (heartbeat, reconciliation, autoscaling,
  gateway reconciliation) carry `#DISABLED-GO-FLEET`.
- Both `/quobyte/metabolomicsgrp/it/llm/gateway-run.sh` and
  `/quobyte/metabolomicsgrp/it/llm/reconcile-gateway.sh` are absent.
- No current `iw-gateway` allocation, and no `sacct` matching allocations since
  October 15. The distinct Rust gateway is running.
- `state/gateway-url` last changed September 29, pointing to
  `hive-dc-7-4-42.hive.hpc.ucdavis.edu:24750`; discovery blindly republished it.
- The archived launcher would enable an eight-GPU keep-warm floor. Restarting
  that old fleet to satisfy monitoring would materially change allocation policy.

`retire_legacy_gateway.py` is the canonical idempotent migration. Install beside
`monitoring/bin/refresh-targets.sh`, inspect its dry run, then use `--apply`.
It removes exactly the named Go scrape from `prometheus.yml` and
`prometheus.runtime.yml`, and removes only Go endpoint discovery. Rust, worker,
Slurm and LC-BinBase scrapes, remote-write, history and credentials are preserved.
It rejects unexpected shapes, writes private original backups, and restores
already-written files if a later write fails.

Validate prospective and final configs using `/bin/promtool` in the existing
Prometheus Apptainer image **inside the existing CPU monitoring allocation**.
Reload the existing Prometheus endpoint with `POST /-/reload`; check that
`iw-gateway` alone leaves `/api/v1/targets`. Restart only the existing verified
`refresh-targets.sh` child of that allocation's batch shell, allowing the batch
supervisor to restart it. Do not restart/cancel the allocation or other children.
The empty `monitoring/sd/gateway.json` is retained as retirement evidence; the
historical `state/gateway-url` remains unchanged.

Do not re-enable the legacy scrape or launch its gateway without an explicit
new deployment decision. After any external restore of the historical config,
reapply this migration before reloading Prometheus.

The separate lab edge Go console on Zapp continues to serve authenticated
metrics at `https://llm.metabolomics.us/wallboard-metrics`. Its identity remains
`bender-lab`; it must not be relabeled as Hive.
