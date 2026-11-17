# Upgrading the pinned Woodpecker version

Four things are pinned, and a bump that moves only some of them is the usual way
this goes wrong:

| what | where | note |
| --- | --- | --- |
| `woodpecker_version` | `ansible/roles/woodpecker/defaults/main.yml` | downloads `woodpecker-server_linux_amd64.tar.gz`, but only when `woodpecker_runtime: native` (`tasks/main.yml`); with the apptainer default it is the version the option fixture is named after |
| `woodpecker_agent_version` | same file | downloads `woodpecker-agent_linux_amd64.tar.gz` in `tasks/dispatcher.yml`, which is what the Slurm dispatcher sbatches one-shot agents with; **must equal** `woodpecker_version` — agent and server speak gRPC and upstream does not support a gap |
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
   flag"/"unknown environment variable" and of migration errors.
2. Agents connected: the UI's agent list shows the expected agents with the
   hostnames you expect (the `WOODPECKER_HOSTNAME` change lands here).
3. One **unlabelled** pipeline runs, and one pipeline with
   `labels: {backend: docker}` runs on the local Docker agent — this is the
   scheduling behaviour measured on 3.18.1 and it has to be re-measured, not
   assumed, after a minor bump.
4. A hive job still gets `cluster=hive` and completes on the partition.
5. Old pipeline logs still open in the UI (`woodpecker_log_store: file` serves
   from the file store only).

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
