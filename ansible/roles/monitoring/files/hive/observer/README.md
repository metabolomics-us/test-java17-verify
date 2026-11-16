# Hive observer

Bender observes Hive every five minutes through the authoritative HPC SSH wrapper.
The observer reads login-node metadata only: Slurm controller ping, `sinfo` inventory
of the `low` partition, one `statvfs` request for `/quobyte/metabolomicsgrp`, and
`qinfo --unit bytes quota /quobyte/metabolomicsgrp`. It does not traverse data trees,
write files on Hive, or submit compute jobs. Storage availability on compute nodes
continues to be covered by the separate node-health probes/exclusion controller.

## Install and operate on Bender

```sh
bash install.sh
systemctl --user start hive-observer.service
systemctl --user enable --now hive-observer.timer hive-observer-backup.timer
systemctl --user start hive-observer-backup.service
systemctl --user status hive-observer.timer hive-observer-backup.timer
```

Requires Python 3 standard library, Bash, systemd user services, existing Hive and
Whiteale SSH access, known host keys, and
`~/.agents/skills/ucd-hpc/scripts/hpc-ssh.sh`. Whiteale must already run the node
exporter textfile collector, with SSH user membership in `node_exporter_textfile`.
Installation preserves existing archives and does not enable timers automatically.
The observer is independent of Hive, so loss of Hive SSH becomes a recorded check
failure. Loss of Bender or publication becomes stale telemetry in Grafana.

Runtime: `~/.local/libexec/hive-observer/`. Private state:
`~/.local/state/hive-observer/observations.sqlite3` (0600, directory 0700).
No automatic deletion: retain the archive through at least the end of 2027.
The daily backup service makes a consistent SQLite snapshot and atomically sends it
to Whiteale `~/.local/state/hive-observer/history.sqlite3`, also private.
To restore, stop the observer timer/service and replace the local database with a
validated copy of this backup. Restart the timer after verifying SQLite integrity.

The runtime locks concurrent local observations. Each remote command has an 8-second
limit, the SSH invocation 43 seconds with a 45-second local cap, publication 30
seconds, and the service 120 seconds. Before filesystem or quota calls, an exact
same-user process match prevents another request while a prior request remains
stuck (including uninterruptible filesystem I/O). The overlap guard failing yields
unknown evidence. No background daemon is installed on Hive.

## Metrics and interpretation

Whiteale receives an atomic dedicated textfile:
`/var/lib/node_exporter/textfile_collector/lcb_hive_observer.prom`.
All metrics carry `cluster="hive"`; capacity also carries
`path="/quobyte/metabolomicsgrp"`. Prefix: `lcb_hive_observer_`.

| Suffix | Labels | Meaning |
| --- | --- | --- |
| `collection_timestamp_seconds` | | Latest completed observation, including failed checks |
| `check_success` | `check` | 1 success, 0 failure or unknown |
| `check_observed` | `check` | 1 measured success/failure, 0 unknown evidence |
| `check_duration_seconds` | `check` | Elapsed check time including unsuccessful attempts; SSH includes all remote probes |
| `check_timestamp_seconds` | `check` | Attempt timestamp; does not imply success |
| `storage_size_bytes`, `storage_used_bytes`, `storage_available_bytes` | `path` | Current filesystem `statvfs` view; **not the tenant quota** |
| `quota_used_bytes`, `quota_limit_bytes` | `path` | Current tenant logical bytes from `qinfo` |
| `scheduler_nodes` | `state` | Number of low-partition nodes; Slurm suffix flags preserved verbatim |
| `monthly_check_samples` | `month`, `check`, `result` | Archived sampled success/failure/unknown counts |
| `monthly_check_incidents` | `month`, `check` | Observed failure episode starts in that UTC month |
| `monthly_quota_first_used_bytes`, `monthly_quota_last_used_bytes`, `monthly_quota_peak_used_bytes` | `month`, `path` | Archived monthly quota observations |

Checks are `ssh`, `scheduler`, `storage`, and `quota`. During SSH loss, only SSH is an
observed failure; dependent checks are unknown. Malformed or ambiguous metadata is
unknown, command failures/timeouts are failures, and capacity gauges are omitted
unless a current measurement is valid. A quota command failure does not by itself
prove the storage service is down. These are observations from the login node and
our account's perspective, not an administrator's cluster-wide diagnosis.

Monthly rollups are gauges recomputed from durable history, limited to the latest
24 calendar months. They remain visible with central Prometheus's shorter retention.
Do not apply `rate()` or `increase()` to them. An episode ends on a recovery sample,
an unknown sample, or a polling gap over 450 seconds. A later failure begins a new
observed episode. Counts are sampled failure episodes, not verified root-cause
incidents; intervals are observation boundaries, **not exact outage duration**.
Freshness must be checked alongside current success values, because failed publication
leaves the previous textfile in place. All monthly history begins when deployed;
there is no synthetic backfill for earlier incidents.

## Year-end evidence

```sh
~/.local/libexec/hive-observer/hive_observer.py --report 2026-10..2026-12 > hive-2026.json
~/.local/libexec/hive-observer/hive_observer.py --report 2026-11
```

Reports are UTC JSON from SQLite and make no remote calls. They include sampled
success/failure/unknown counts, expected and missing sample counts, leading/trailing
unsampled time, internal polling gaps, incident observation boundaries, storage and
quota peaks, first/last measured values, net growth, and measured check latency
(sample count, mean, maximum and nearest-rank p95). Missing intervals are unknown;
do not add them to observed failure durations. Each sample also stores the local node-health controller's desired exclusions,
automatic quarantines, manual holds, generation, and last-run result when its
heartbeat is no older than 10 minutes and the selected fields validate. A missing,
invalid, or stale snapshot remains unknown. The report includes peak desired and
automatic exclusion counts and the union of nodes observed quarantined. These are
desired policies, not proof of successful publication or per-node outage duration.

The SQLite payload retains failure
reason categories to distinguish SSH transport loss from metadata failures. Metrics
omit raw command output, credentials, job identifiers, and high-cardinality errors.

## Automatic monthly review

`hive-observer-review.timer` runs on the first UTC day of each month at 00:15,
with a persistent catch-up trigger and an additional startup run. It uses the local
archive only and sends no messages. Enable it after installation:

```sh
systemctl --user enable --now hive-observer-review.timer
systemctl --user start hive-observer-review.service
~/.local/libexec/hive-observer/monthly_review.py --include-partial
```

Private JSON and readable Markdown reports are written under
`~/.local/state/hive-observer/reports/` (directory 0700, files 0600).
Every completed UTC month beginning with the first recorded observation is checked
on each run, so missed months are caught up. Identical reports are not rewritten;
a missing JSON or Markdown companion is repaired. The optional current-month
baseline is explicitly named `YYYY-MM-partial` and never presented as a completed
month. There are no synthetic reports before recording began. The existing daily
SQLite backup retains the source evidence from which these reports can be regenerated.

Reviews include sample coverage and gaps, failed/unknown samples and period-local
failure runs, affected quarantined nodes, measured quota first/last/peak/net growth,
and attempt latency p95/maximum. Recommendations follow the recorded evidence;
they do not assign root causes, infer precise downtime, or project annual growth.
A failure run crossing a month boundary is counted in each affected month's review,
so summing monthly runs does not yield a unique annual incident count. Use the
existing inclusive date-range archive report for year-end review. Comparisons must
account for differing observation coverage, particularly the first deployment month.

## Verification

```sh
python3 -m unittest discover -s . -p 'test_*.py' -v
ruff check hive_observer.py test_hive_observer.py
bash -n install.sh probe.sh
```

After installation, validate the systemd units and one real observation, then run
`promtool check metrics` on the published textfile and query Prometheus/Grafana.
