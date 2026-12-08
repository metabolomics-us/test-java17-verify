# CI runtime and resource review — 2026-12-08

## Findings

WCMC and InferWeave's Rust gate already use a larger Hive profile. Both
explicitly select `cluster: hive-heavy`.
The canonical runner config assigns that pool 16 logical CPUs and 64 GiB per
agent. These workflows run through Hive's local/Apptainer backend, not the
Whiteale Docker pool. Do not silently move them to Docker or reduce their
existing profiles when enabling per-project Docker budgets.

Read-only queries against Woodpecker's PostgreSQL history covered the preceding
30 days. Durations below include only successful workflows with valid start/end
timestamps, not failed or canceled runs. Matrix shards are separate samples.

| Project / workflow | Successful samples | Median runtime | 95th percentile |
|---|---:|---:|---:|
| WCMC / wcmc | 192 | 72.3 min | 97.5 min |
| InferWeave / rust | 277 | 84.8 min | 115.4 min |
| go-modules / go-test (shards) | 3,656 | 13.6 min | 28.2 min |
| agar / woodpecker | 532 | 24.0 min | 41.9 min |
| RTQC_v1 / woodpecker | 45 | 6.1 min | 9.1 min |
| wcmc-data-portal / ci | 25 | 1.7 min | 2.9 min |

WCMC's `test` step dominates: 202 successful step samples had a 70.4-minute
median and 95.8-minute p95. A test step can succeed while later result checks
fail, so its sample count exceeds successful whole workflows. Main workflow
maximum was 119.4 minutes. Creation-to-main-workflow-start delay had a median
of 1.1 minutes and p95 of 142.8 minutes; that includes CI/scheduler waiting,
not compute usage. Whole pipeline duration also includes release/deploy work:
pipeline 392 took 201.8 minutes, of which the main workflow was 84.3 minutes
and deploy was 116.7 minutes.

WCMC config permits a 10-GiB forked JVM heap and a separate 3-GiB Maven heap,
plus code cache, Postgres and Python/native allocations. An 8-GiB budget cannot accommodate both configured heap maxima. These are
ceilings, not measured or necessarily concurrent usage; they support retaining
the existing profile but do not establish a minimum allocation or prove that
64 GiB is necessary. InferWeave's current Rust workflow
also records that its four-CPU runs took about two hours before selecting the
heavy profile. The standard Hive pool is currently 4 CPUs/16 GiB, not 4/8.

## Recommendation

- Preserve WCMC and InferWeave at their existing 16-CPU/64-GiB heavy profiles.
- Keep 4 CPUs/8 GiB as the initial default only for the new Whiteale Docker
  policy; it is not a replacement for every Hive profile. No project override
  has been applied based on runtime alone.
- Do not reduce the standard Hive pool from 16 to 8 GiB without peak-memory
  measurements, especially for sharded database/integration tests.
- Measure allocation-level memory peak and CPU time before trying WCMC at
  32 GiB or changing its CPU count. More resources will not remove its measured
  scheduling delays by itself.

## Evidence and limits

CI records were read through PostgreSQL peer authentication on hazy in explicit
read-only transactions with statement timeouts. No CI/API tokens were printed.
Retired agent rows have been removed, so recent workflow agent IDs no longer
join to host/job names. The sampled WCMC test log had no peak-memory summary.
Hive login reports a maintenance closure until 2026-12-14 18:00 PST, preventing
fresh `sacct` retrieval. Therefore actual WCMC peak RSS and CPU utilization
remain unverified. Whiteale accounting is not a substitute for the Hive jobs.
The canonical runner's heavy-pool comment explicitly says its memory allowance
is unmeasured and that 32 GiB should be considered only after peak RSS is known.

Sources:
- https://ci.metabolomics.us/repos/110/pipeline/392
- https://github.com/metabolomics-us/wcmc/blob/master_ai/.woodpecker/wcmc.yaml
- https://github.com/InferWeave/inferweave/blob/main/.woodpecker/rust.yaml
- https://github.com/metabolomics-us/go-modules/blob/main/.woodpecker/go-test.yaml
- https://github.com/metabolomics-us/woodpecker-slurm/blob/main/clusters/hive.env

The new per-project Docker scheduler does not yet impose a shared repository
quota on the separate Hive/Apptainer dispatcher. Extending that behavior across
both backends is separate from preserving their existing resource profiles.
