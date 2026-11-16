# Hive and Quobyte reliability monitoring

Monitoring began on 2026-10-22. Use the [Hive reliability dashboard](https://grafana.metabolomics.us/d/hive-reliability) for current checks, Quobyte quota/capacity, metadata latency and monthly evidence. The [node-health dashboard](https://grafana.metabolomics.us/d/hive-node-health) explains individual desired exclusions and recovery probes.

Cubert's unattended wallboard shows Hive status in its persistent header across all ten screens, desired exclusion counts in the overview, separate filesystem/group-quota capacity on the storage screen, and pageable individual failure/exclusion details. Its collector queries Whiteale; no Hive or Grafana credentials reach the browser. Wallboard source is in the separate local `cubert-ansible` repository, branch `feat/unattended-wallboard`.

Bender's `hive-observer.timer` runs every five minutes. It checks login access, Slurm controller/inventory and Quobyte filesystem/quota metadata without walking the share or submitting a job. Existing compute-node storage probes remain responsible for node-local faults. The observer uses the existing Whiteale node-exporter textfile collector; it remains independent of the Hive monitoring allocation. Stale or unavailable evidence cannot report healthy.

The private SQLite archive and daily independent Whiteale backup retain timestamped observations, failures, unknown periods, metadata latency, capacity, and fresh desired node-policy snapshots. Monthly aggregates are republished from that archive, so they remain available beyond Prometheus's 30-day raw retention. Samples do not reconstruct earlier incidents or measure precise downtime between checks.

Source/install/report details are in [the observer runbook](../ansible/roles/monitoring/files/hive/observer/README.md). For year-end analysis:

```bash
~/.local/libexec/hive-observer/hive_observer.py --report 2026-10..2026-12 > hive-2026.json
```

Compare failed observations and observed failure episodes by check, missing coverage, affected quarantined nodes, quota growth/peak and metadata latency. Correlate episode timestamps with HPCCF tickets before assigning a backend root cause. Observations are scoped to our login/account and `/quobyte/metabolomicsgrp`, not administrator access to Quobyte servers or every Hive workload.

## Dashboard-only alerts

`hive-reliability-rules.yml` adds:

- Missing/stale external observer evidence (15-minute freshness limit plus 2-minute hold).
- Fresh, observed failed checks held for 5 minutes.
- Group quota above 85% / 95% for 15 minutes.

These appear in Prometheus and the existing Cubert incident feed. No outbound notification destination is configured by this change. Current quota/access checks do not imply compute-node storage is healthy; desired node quarantines remain separately visible.

The Ansible monitoring role installs the rules and includes their path. For a scoped deployment preserving all current live scrape configuration, copy the rule file to Whiteale and run `ansible/scripts/install-hive-reliability-rules.py` there with sudo and the copied file as its sole argument. It validates rules/configuration, keeps a protected original-config backup, reloads Prometheus, and restores prior configuration on failure. Repeating identical installation is unchanged.

Validation: run `promtool test rules hive-reliability-rules.test.yml` beside the rule file; run observer Python tests and the separate Cubert Python/JavaScript suites. Validate every dashboard expression against live Prometheus after deployment.

## Dashboard navigation

The node-health dashboard opens with collection/controller status and scheduling
counts, immediately followed by desired exclusions and latest probe evidence.
Excluded nodes and unknown/fault outcomes sort first; controller execution and
generation diagnostics follow the evidence and trends.

The reliability dashboard keeps current check/quota status at the top, puts
metadata latency alongside quota trends, and gives each check a separate status
timeline lane. Gaps remain unknown. History coverage and archive/time-picker
semantics appear directly above monthly totals. Both Grafana dashboards refresh
every minute; Cubert collection retains its existing independent cadence.

Cubert preserves known failed checks even when dependent observations are unknown.
Scrape counts, service rows and current failure lists use consistent freshness:
observations older than the greater of 90 seconds or twice their scrape cadence
are unknown, including elapsed collection age. A missing/stale Prometheus source
cannot contribute healthy scrapes. Five-minute storage scrapes keep their longer
cadence allowance.
