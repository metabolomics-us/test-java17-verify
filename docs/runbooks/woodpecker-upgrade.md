# Upgrading the pinned Woodpecker version

Four things are pinned, and a bump that moves only some of them is the usual way
this goes wrong:

| what | where | note |
| --- | --- | --- |
| `woodpecker_version` | `ansible/roles/woodpecker/defaults/main.yml` | downloads `woodpecker-server_linux_amd64.tar.gz`, but only when `woodpecker_runtime: native` (`tasks/main.yml`); with the apptainer default it is the version the option fixture is named after |
| `woodpecker_agent_version` | same file | downloads `woodpecker-agent_linux_amd64.tar.gz` in `tasks/dispatcher.yml`, which is what the Slurm dispatcher sbatches one-shot agents with; **gated equal** to `woodpecker_version` because drift there is silent — the wire tolerates a gap inside one gRPC proto version, see "Why the agent can lag the server" |
| `woodpecker_server_image`, `woodpecker_agent_image` | same file | official OCI images, pinned by **index digest**, tags in the comment above each for humans |
| `woodpecker_slurm_version` | same file | the `metabolomics-us/woodpecker-slurm` commit cloned to `{{ woodpecker_ci_dir }}/runner` on the head (`tasks/dispatcher.yml`), i.e. the code that turns CI requests into `sbatch` agents — separate repo, its own release cycle, do not move it in the same breath unless the agent contract changed |

The oauth2-proxy image is unrelated to Woodpecker and does not move with it.

## Pick the version from the release notes, not from "latest"

Upstream ships a release, then sometimes immediately flags it as broken. 3.20.0's
own notes carry `⚠️ this release has an unintended breaking change (#7398), use
3.20.1` — an envsubst dependency bump that altered `${...}` substitution inside
pipeline configs, which is how CI YAML builds its environment. So 3.20.1 was
pinned, not 3.20.0. Read the notes of every version being skipped over: they are
short, and they list the security fixes you are picking up (3.20.0 alone carried
"Remove agent token from process os environments", "Do not log bearer credentials
at trace level", "Rotate repo JWT on repo repair"; 3.19.0 carried "Prevent
injection of matrix env vars into default clone step").

Also read what could change behaviour rather than names — 3.19.0 added
*Server side enforced agent labels* (#4131), which touches how labelled work is
routed to agents, and this cluster routes on labels (see
`woodpecker_default_workflow_labels`).

## Prove the options we set still exist

Ansible renders `/etc/woodpecker/server.env` and the local agent's env from
templates. Woodpecker ignores option names it does not define — no error, no log
line — so a renamed option survives a bump looking configured while doing nothing.
The gate is `scripts/test-woodpecker-env-options.sh`, offline, against
`scripts/fixtures/woodpecker-options-<version>.json`:

```
scripts/capture-woodpecker-options.sh v3.20.1 \
    scripts/fixtures/woodpecker-options-3.20.1.json     # needs network, run once per bump
bash scripts/test-woodpecker-env-options.sh             # runs in scripts/test-all.sh, so in CI too
```

It fails until the new version's fixture is captured, then checks that every
`WOODPECKER_*` the templates write is defined in the pinned build's source, that
the two versions and the two image pins agree, that the image refs stayed
digest-pinned, and that the official build still does **not** define the
forward-auth family (fork-only, see `woodpecker-forward-auth.md`). What it cannot
check is behaviour — a name surviving does not mean the feature still behaves.

For 3.18.1 → 3.20.1 the captured sets show `server_flags` and `agent_flags`
identical and `other_env` only gaining names (`WOODPECKER_PERM_SYNC_INTERVAL`,
`WOODPECKER_SHELL_PATH_*`, two k8s user-namespace options): nothing removed,
nothing renamed, so every setting in `server.env` still applies.

Two option names were corrected while doing this bump, because they were already
doing nothing at 3.18.1:

* `WOODPECKER_AGENT_NAME` → `WOODPECKER_HOSTNAME`. The first does not exist anywhere
  in upstream source at either tag; the agent's identity comes from `hostname`
  (`cmd/agent/core/agent.go` uses it as the agent's name and as the hostname label,
  falling back to `os.Hostname()`).
* `WOODPECKER_FILTER_LABELS` → `WOODPECKER_AGENT_LABELS`. Both still work at v3.20.1
  (`cli.EnvVars` lists the old name as an alias) but upstream's comment says the
  alias is removed in v4.x.

## Back the database up before converging

Migrations run automatically when the new server starts and they are **forward
only** — there is no downgrade path. Production overrides the role's sqlite default
in `ansible/group_vars/head.yml` (`woodpecker_database_driver: postgres`,
`woodpecker_database_datasource: "{{ vault_woodpecker_database_dsn }}"`), i.e. the
shared PostgreSQL on hazy through pgbouncer, so take a dump of that database first
and put it where the CI host cannot reach it:

```
pg_dump --format=custom --file=woodpecker-pre-3.20.1.dump "<the DSN in the vault>"
```

If a host is running the role's default (`woodpecker_database_driver: sqlite3`),
back up `{{ woodpecker_data_dir }}/woodpecker.sqlite` (plus its `-wal`/`-shm`) with
the server stopped instead.

Rolling back then means: restore that dump, re-pin the previous digests (they are
in `git log -p ansible/roles/woodpecker/defaults/main.yml`), converge again. A
newer server against an old migrated schema is not a supported state, so never
roll back the binaries alone.

## Converge, then re-check behaviour

The role is applied by `ansible/site.yml` (`{ role: woodpecker, tags: [woodpecker,
ci] }`) to the head, which is where CI runs — the `[ci]` group in
`ansible/inventory/hosts.ini` is deliberately empty (fry's own config lives in the
separate fry-ansible repo):

```
cd ansible
ansible-playbook site.yml --limit head --tags woodpecker --check --diff
ansible-playbook site.yml --limit head --tags woodpecker
```

Check, in this order, because each one is a different failure mode:

1. `systemctl status woodpecker-server` up, and the logs free of "unknown
   flag"/"unknown environment variable" and of migration errors. The version
   banner is the check (`starting Woodpecker server with version '3.20.1'`).
2. Agents connected: the UI's agent list shows the expected agents with the
   hostnames you expect (the `WOODPECKER_HOSTNAME` change lands here). If the
   UI is unreachable, the same list is `select name, backend, version,
   custom_labels, to_timestamp(last_contact), to_timestamp(last_work)
   from agents order by last_contact desc` on the `woodpecker` database — that
   is what the UI reads. An agent's banner is `next-<commit>`, not the tag:
   `next-3f1bb0bd0d` **is** 3.20.1 (`v3.20.1` = commit `3f1bb0bd0db2`), so
   compare the commit, never the word "next".
3. One **unlabelled** pipeline runs, and one pipeline with
   `labels: {backend: docker}` runs on the local Docker agent — this is the
   scheduling behaviour measured on 3.18.1 and it has to be re-measured, not
   assumed, after a minor bump.
4. A hive job still gets `cluster=hive` and completes on the partition.
5. Old pipeline logs still open in the UI. Only where the role default
   (`file`) applies: the head overrides it with
   `woodpecker_log_store: database` (`ansible/group_vars/head.yml:35`, because
   the file store has no retention knob), so on the head history stays readable
   across an upgrade and this check is about the *other* hosts.

## Deployed on the head: 2026-11-16 22:57:35 PST

`ansible-playbook site.yml --limit head --tags woodpecker` → `ok=23
changed=7 unreachable=0 failed=0`; handlers restarted `woodpecker-server`,
`oauth2-proxy-ci` and `woodpecker-agent`. Measured afterwards:

* Unit and image: `woodpecker-server-0f31560e29d6.sif` in the unit; log line
  `starting Woodpecker server with version '3.20.1'`; no unknown-flag and no
  migration errors. The only errors in the window were
  `queue.Done: cannot ack workflow` lines, which appear **before** the restart
  as well (22:47 vs 22:57) and so are pre-existing, not bump fallout.
* Agents (queried from the `agents` table): the local Docker agent registered
  as `kvm-node-12-ci-agent`, backend `docker`, version `next-3f1bb0bd0d`,
  labels `{"backend":"docker"}` — the `WOODPECKER_HOSTNAME` and
  `WOODPECKER_AGENT_LABELS` corrections both landed — and its `last_work` moved
  past the restart, so it executed work. That `next-…` string is the correct
  3.20.1 build, not a dev image -- see "Who updates the hive agent binary" below
  for the digest/tag/commit proof. Six one-shot hive agents registered in the
  same window with labels `cluster=hive` / `cluster=hive-heavy`, all reporting
  3.18.1.
* Pipelines started after the restart, tallied at 07:45Z: 9 success, 7 still
  running, 1 killed. The killed one (pipeline 15373, repo 120, a
  `pull_request` build) had `checkout`, `structural-gates`, `freshness`,
  `applicability` and `unit-gates` already through, and `ui-gates`
  reporting `Canceled` 35 minutes *after* the restart — and the 30 minutes
  **before** the restart contained 19 killed pipelines on their own, so kills
  are this fleet's normal superseded-PR-cancel pattern, not restart damage.
  Re-tally with the `pipelines` query above rather than trusting this number.
* Closed from this checklist: check 3's labelled half -- a workflow with
  `labels: {backend: docker}` seen running on the docker agent specifically.
  Proven on 2026-11-17 in **pipelines 188 and 189** (repo 34, branch
  `ci/probe-docker-label-routing`): `workflows.agent_id` was **11559**
  (`kvm-node-12-ci-agent`, `backend=docker`, capacity 8) both times, and the
  `route-proof` step passed in 3-4 s. The earlier `probe/backend-label` attempt
  failed only because `labels:` was written as a string, not a map. Two things
  the probe established beyond the assignment itself:

  * a workflow declaring **any** label of its own gets no
    `WOODPECKER_DEFAULT_WORKFLOW_LABELS` (`cluster=hive`) -- see
    `pipeline/frontend/builder/builder.go:201-205` at v3.20.1 -- which is why a
    `backend: docker` request schedules at all; and
  * `whiteale-docker-9905` carries `{"!backend":"docker","cluster":"hive"}` and
    is correctly excluded, so the label is a requirement, not a preference.

  Reproduce with `SELECT p.number, w.agent_id, a.name FROM pipelines p JOIN
  workflows w ON w.pipeline_id=p.id JOIN agents a ON a.id=w.agent_id WHERE
  p.repo_id=34 AND p.number IN (188,189);` against the server database, or read
  the `secrets` workflow that now depends on this routing daily.
* Version skew measured, not assumed: the one-shot hive agents report **3.18.1**,
  a build whose official tarball hashes `sha256:303bd91d1fc2…` (3.20.1 is
  `sha256:3df4f4cd21f1…`), and they stayed connected — see "Why the agent can
  lag the server". Which *file* they exec is **not** established: a beegfs binary
  with the 3.18.1 hash exists, but the head does not run the dispatcher that
  would have placed it (see the next section), so treat the two facts separately. `scripts/fetch-agent.sh` in
  `metabolomics-us/woodpecker-slurm` now defaults to 3.20.1 (PR #29), but
  nothing runs it automatically, so the beegfs binary these agents exec is
  still the 3.18.1 one until someone runs it.

Pre-migration dump: `pg_dump --format=custom` of the live server to
`/root/backups/woodpecker-pre-3.20.1-20261117T063024Z.dump` — 9.9 GB, 156 TOC
entries including `log_entries` (71,752,097 rows live at dump time). Two copies:
`/root/backups/` on the head (fast restore) and `~/backups/woodpecker/` on the
workstation (off-host), the latter verified with `pg_restore --list`.

Getting `main` onto the head without credentials: the deploy checkout has no
GitHub credential helper, so `git fetch` over https fails with "could not read
Username". Bundle it instead:

```
git bundle create /tmp/main.bundle origin/main
scp /tmp/main.bundle whiteale:~/
ssh whiteale 'sudo -H git -C /root/cluster fetch ~/main.bundle main:main && sudo -H git -C /root/cluster checkout main'
```

## Why the agent can lag the server

`cmd/agent/core/agent.go:147-157` makes the **agent** refuse to connect when the
server's reported gRPC version differs from `agent_rpc.ClientGrpcVersion`, and
that constant is `proto.Version` (`rpc/proto/version.go`), which is **16 at both
`v3.18.1` and `v3.20.1`** — so a gap inside one proto version is tolerated on
the wire, which the 3.18.1 hive agents above demonstrated against a 3.20.1
server. `woodpecker_agent_version` is still gated equal to `woodpecker_version`
because it is what the dispatcher downloads for *new* one-shot agents -- on hosts
where `woodpecker_dispatcher` is on, which the head is not, as the next section
spells out -- and drift there is invisible until a proto version changes. Move the fetched binary
deliberately rather than letting it drift:

```
scripts/fetch-agent.sh clusters/hive.env 3.20.1   # prints the sha256; expect 3df4f4cd21f1…
```

### Who updates the hive agent binary: not this repo, as deployed (2026-11-17)

That command is real, and `woodpecker_agent_version` is the right knob, but do
not read the paragraph above as "a converge moves the hive agents". Measured:

* `ansible/group_vars/head.yml` sets **`woodpecker_dispatcher: false`** ("Hive
  dispatches its own agents; the whiteale-era Slurm dispatcher stays off"), so
  `tasks/dispatcher.yml` -- the one place `woodpecker_agent_version` becomes a
  binary on disk -- does not run on the head.
* Nothing named `woodpecker_dispatcher*` exists in `systemctl list-units --all
  '*wpci*'` or in the CI user's crontab; the only dispatcher-ish units are
  `wpci-docker-pool.service` + its timer, both for the beegfs docker pool.
* `/mnt/beegfs/home/wohlgemuth/woodpecker/bin/woodpecker-agent` is the official
  3.18.1 binary (sha256 `303bd91d…`, 60,887,200 bytes, mtime Sep 8 16:38) and
  its sibling clone `…/woodpecker/runner` sits at `274d700` =
  `woodpecker-slurm` PR #5 while that repo's main is at PR #29. Whiteale-era
  leftover, not a live hive path.
* The beegfs docker pool (`wpci-docker-pool.timer`, system unit, runs
  `runner/bin/wpci-docker-supervise clusters/whiteale-docker.env` as
  `wohlgemuth` every minute) is **not deployed by this pin**. As of 2026-11-21
  the clone is a detached `274d700` with uncommitted tracked edits and untracked
  copies of the docker-pool files (identical to woodpecker-slurm main of
  2026-10-22 except `bin/wpci-docker-agent`), so a `git checkout`/pull there
  fails on the dirty tree. Roll a docker-pool change out by replacing just the
  changed file in that clone (backup first), then confirm a *new* agent
  carries it: new `wpci-whiteale-docker` Slurm jobs pick it up, a running
  agent (7-day job) keeps the old environment until it ends. Check the one
  variable, never the whole environment:
  `tr '\0' '\n' < /proc/<agent-pid>/environ | grep -a '^WOODPECKER_RETRY_TIMEOUT='`
  (`WOODPECKER_RETRY_TIMEOUT=13h` since woodpecker-slurm #33).
* The path `clusters/hive.env` names (`WPCI_DATA=/quobyte/metabolomicsgrp/it/server/woodpecker`)
  does not exist on the hive submit host reachable as `fry.fiehnlab.ucdavis.edu`
  (it answers as `zapp`), so the hive pool's binary was not located from either
  the head or that host. Treat "the hive agents run X because file Y says so" as
  unproven; what is proven is the version they *report*.
* Reported versions, from the server DB (`agents.version` is the agent's own
  `version.Version`, compiled in, `cli/internal/log/setup.go:41`). Since the
  06:30:49Z restart, 8 agents registered: 7 one-shot hive agents named
  `hive-overflow-hive-as-11-3-39-25772507` (pool-node-slurmjob, backend `local`),
  all **3.18.1**, plus `kvm-node-12-ci-agent` (backend `docker`) reporting
  **`next-3f1bb0bd0d`**.
* `next-3f1bb0bd0d` is *not* a stray dev build: `v3.20.1` points at commit
  `3f1bb0bd0db28e410ad797034d75780116122c91` ("🎉 Release 3.20.1 (#7427)",
  2026-10-29T19:38:42Z), and the container runs exactly
  `woodpeckerci/woodpecker-agent@sha256:a7d7299a13ad…` (created
  2026-10-29T19:38:42Z, the digest Docker Hub serves for the `v3.20.1` tag).
  Upstream stamps the **server** image with `3.20.1` but the **agent** image with
  `next-<sha>`. So `agents.version` is a version *string*, not a version
  guarantee: read it together with the image digest, never instead of it.

So the hive side closes by running the command above where hive's `WPCI_DATA`
actually lives -- an ops step on the hive submit host, not a converge here -- and
it is not urgent, because proto 16 is shared and the skew was observed working.
Two gaps to fix in code, both filed:

* `tasks/dispatcher.yml` guards the binary with `creates: …/bin/woodpecker-agent`,
  so once a binary exists the version pin is a permanent no-op: bumping
  `woodpecker_agent_version` silently keeps the old agent. A version bump needs a
  versioned marker (and a checksum), not file existence.
* The hive pool needs a binary path that something owns, pins and verifies.

## What this bump did (3.18.1 → 3.20.1, 2026-11-17)

* `woodpecker_version` / `woodpecker_agent_version` → `3.20.1`; images →
  `woodpecker-server@sha256:0f31560e29d6…` and
  `woodpecker-agent@sha256:a7d7299a13ad…`, whose amd64 image configs (created
  2026-10-29T19:38:42Z) have entrypoints `/bin/woodpecker-server` and
  `/bin/woodpecker-agent` — the paths the unit templates mount, read from the
  image config rather than assumed.
* Fixture `scripts/fixtures/woodpecker-options-3.20.1.json` captured; option sets
  compared against `v3.18.1` (nothing removed or renamed).
* The two dead option names above corrected.
* Still not affected: forward-auth remains fork-only — no `WOODPECKER_FORWARD_*`
  name exists anywhere in the `v3.20.1` tree (0 matching files over `*.go`/`*.md`,
  same at `v3.18.1`), and the option fixtures assert that the three
  `WOODPECKER_FORWARD_AUTH*` names are absent from the official build, so issue #254
  stays open after this bump. (The bare word "forward" appears in 7 unrelated `.go`
  files, which is why the gate checks names, not words.)
