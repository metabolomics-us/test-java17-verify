# MCP server as a Slurm job (Apptainer, behind nginx)

Deploys the LC-BinBase / central MCP server (`go-modules/go-assistant-mcp/cmd/server`)
as a Slurm job in an Apptainer container, fronted by the head's nginx, entirely from
Ansible (`roles/mcp`). It **replaces** the systemd `--user` unit and
`go-modules/scripts/deploy_mcp_standalone.sh`, which stay untouched and the unit
stays stopped-but-intact until the cutover has proven itself (see the checklist).
Host-side background: [mcp-lc-binbase.md](mcp-lc-binbase.md).

Everything is **off by default** (`mcp_job_enabled: false`): nginx keeps its
loopback upstream `127.0.0.1:8180` and Prometheus its single target. Merging does,
however, change two things on the live head, even with the job disabled: the nginx role
creates `/etc/nginx/mcp`, seeds `upstream.inc` with the loopback upstream (if absent) and
reloads nginx; and `mcp.conf` is replaced (upstream moved into the include, the
`proxy_next_upstream` retry, `proxy_cache off`/`gzip off`, and `/healthz` proxied with
short timeouts plus a new static `/nginx-healthz`). With the loopback seed the served
behaviour is the same as before: `/healthz` reaches the systemd unit, as it did when the
vhost proxied everything. Minimum ansible-core for the mcp role: **2.14** (the head's version per
`requirements.yml`); syntax-checked against 2.14.18 and 2.22.

## Shape

```
client --443--> nginx (head, kvm-node-12) --/healthz proxied to the backend; /nginx-healthz static
                  |  upstream mcp_backend (/etc/nginx/mcp/upstream.inc)
                  |    server <node-a>:8181 max_fails=3 fail_timeout=10s          (primary)
                  |    server <node-b>:8182 max_fails=3 fail_timeout=10s backup   (only DURING a rollout)
                  v
          Slurm job mcp-<slot> on that node: apptainer exec mcp-<commit12>.sif
          (env file bind-mounted read-only, listens 0.0.0.0:<slot port>)
```

Two fixed **slots** (`mcp_slots`), each pinned to one node and one port. Slots make the
upstream, the node firewall rule and the Prometheus targets static and known in
advance. A rollout starts the job in the idle slot, swaps nginx, cancels the old job
(overlap start: the new job is healthy before nginx moves).

| Piece | Where |
|---|---|
| role | `ansible/roles/mcp` (account, dirs, secrets check, image, per-slot sbatch scripts); rollout/rollback/firewall are `tasks_from` entry points |
| playbooks | `playbooks/mcp.yml` (converge + node firewall, starts no job), `mcp-rollout.yml`, `mcp-rollback.yml` |
| nginx | `roles/nginx/files/conf.d/mcp.conf` includes `/etc/nginx/mcp/upstream.inc`; the nginx role seeds it with the loopback unit (`force: false`, so converges never undo a rollout); the mcp role rewrites it |
| monitoring | `roles/monitoring/templates/prometheus.yml.j2`, job `mcp`: legacy `127.0.0.1:8180` (while `mcp_scrape_legacy`) plus each slot `node:port` with a `slot` label |
| state | `<mcp_root>/state/{active_slot,job.<slot>,sif.<slot>,previous_sif}` |

## Variables

Defaults are in `roles/mcp/defaults/main.yml`; the three shared switches are in
`group_vars/all/main.yml` because nginx and monitoring read them too.

| Variable | Default | Meaning |
|---|---|---|
| `mcp_job_enabled` | `false` | master switch (role, scrape targets, alerts); **commit it as `true`, with the image pins, at the cutover** (below) |
| `mcp_slots` | `a: kvm-node-3:8181`, `b: kvm-node-4:8182` | the pair; **guessed**, confirm |
| `mcp_scrape_legacy` | `true` | keep scraping the systemd unit until it is retired |
| `mcp_root` | `/opt/ohpc/pub/mcp` | shared (BeeGFS) root: images, slurm, logs, state, secrets, build |
| `mcp_env_file` | `<root>/secrets/mcp.env` | placed by hand, bind-mounted read-only; never written by Ansible, which only checks key names and line shapes (never prints a value) |
| `mcp_required_env_keys` | `LCB_DATABASE_{HOST,PORT,DATABASE,USER,PASSWORD}`, `MCP_READER_DATABASE_{HOST,PORT,USER,PASSWORD,DATABASE,SSLMODE}`, `MCP_SQL_POOL_MAX`, `MCP_OAUTH_{ISSUER,JWKS_URL,CLIENT_IDS}`, `MCP_RESOURCE_URI`, `MCP_RESOURCE_HOSTS` | key **names** that must have a value; checked by Ansible (names and line numbers only, same rules as the job's loader: CRLF, empty values, non-`KEY=VALUE` lines, reserved names) and by the job at start |
| `mcp_image_mode` | `build` | `build` from go-modules, or `pull` an OCI ref |
| `mcp_source_repo` / `mcp_source_branch` | `git@github.com:metabolomics-us/go-modules.git` / `main` | |
| `mcp_source_commit` | *(none, required)* | 40-hex commit; must be an ancestor of `origin/main` |
| `mcp_builder_repo` / `mcp_builder_digest` | `golang` / *(required)* | glibc Go with gcc, e.g. tag `1.26.3-bookworm` |
| `mcp_runtime_repo` / `mcp_runtime_digest` | `debian` / *(required)* | **same distro release as the builder** (`bookworm-slim`) so libc matches |
| `mcp_sif_sha256` | empty | optional pin of the SIF itself (see below) |
| `mcp_oci_ref` | empty | `pull` mode: `registry/repo@sha256:...` |
| `mcp_partition`, `mcp_cpus`, `mcp_mem`, `mcp_walltime` | `compute`, `2`, `4G`, `7-00:00:00` | job size; **guessed** |
| `mcp_rollout_min_remaining` | `259200` | seconds of walltime left below which a rollout renews the job instead of being a no-op |
| `mcp_rollout_force` | `false` | renew even when the active job would be kept |
| `mcp_signal_lead` | `120` | seconds before walltime the batch shell gets SIGTERM |
| `mcp_health_retries` / `mcp_health_delay` | `60` / `5` | health wait (5 min) |
| `mcp_slurm_account` | empty | `--account`, if the cluster needs one |
| `mcp_slurm_reservation` | empty | `--reservation=<name>`: a reservation for the `mcp` account on the slot nodes (see "Slot protection") |
| `mcp_slurm_exclusive` | `false` | `--exclusive` |
| `mcp_require_slot_protection` | `false` | `true`: the rollout fails unless a reservation or `--exclusive` is set |

Digests: `skopeo inspect --format '{{.Digest}}' docker://golang:1.26.3-bookworm` (and
`docker://debian:bookworm-slim`), reviewed by a human; never a floating tag.

## Image

The server **requires cgo** (pganalyze `pg_query_go`, used by sqlguard/sqlengine). So
`templates/mcp.def.j2` is a two-stage build: a glibc Go image *with gcc* (`CGO_ENABLED=1`)
and a runtime on the **same Debian release**. Do not use alpine or `CGO_ENABLED=0`
(the old `Dockerfile.mcp` and `deploy_mcp_standalone.sh` do; they are retired only
after cutover and are not changed here).

`tasks/image.yml` does: fresh `git clone` into `<root>/build/work` (never a reused tree),
assert `mcp_source_commit` is an ancestor of `origin/main`, check it out detached,
render the def, build to `mcp-<commit12>.sif.partial`, rename into place (so a half
build is never runnable), remove the tree. Equivalent by hand, as the `mcp` user:

```sh
git clone --no-checkout git@github.com:metabolomics-us/go-modules.git work/src
git -C work/src merge-base --is-ancestor <commit> origin/main
git -C work/src checkout --detach <commit>
apptainer build --fakeroot mcp-<commit12>.sif mcp.def     # def rendered from the template
```

Pinning: the commit and both base-image digests are pinned. Apptainer builds are not
bit-reproducible, so the SIF digest is **recorded** in `mcp-<commit12>.sif.sha256` on
first build and **re-verified by every sbatch** (a SIF swapped on the shared
filesystem is refused, exit 77). After a build you have reviewed, set
`mcp_sif_sha256` to pin it; a later build or an altered file then fails the converge.

## The job

`templates/mcp.sbatch.j2`, one rendered script per slot: `--mem`, `--cpus-per-task`,
`--time`, `--requeue`, `--nodelist=<slot node>`, `--signal=B:TERM@<lead>`. The script
runs `apptainer exec --containall --cleanenv --writable-tmpfs` with the env file
mounted **read-only** at `/run/secrets/mcp.env`, read *inside* the container so
values never appear on a command line, in the sbatch script or in `scontrol show job`.
The file is parsed literally, never evaluated as shell: one `KEY=VALUE` per line, **no
quoting** (the value is everything after the first `=`, quotes and `$` included),
`#` comment lines and blank lines allowed, empty values, CRLF line endings and the variables `PATH`, `LD_PRELOAD`,
`LD_LIBRARY_PATH`, `BASH_ENV`, `ENV`, `IFS` rejected.
A malformed line or a required key with no value stops the job (exit 78). `MCP_LISTEN_ADDR` is
forced to `0.0.0.0:<slot port>` after the file is parsed; `MCP_BUILD_VERSION` is the
commit12 of the image. SIGTERM (scancel, preemption, the walltime warning) is forwarded
to the server and the script waits for it, within Slurm's KillWait. `--requeue` only
re-runs after node failure/preemption; a crash (non-zero exit) is **not** retried, so
watch `up{job="mcp"}`.

Walltime is a week on purpose, and **nothing renews the job except a rollout**: when the
walltime ends Slurm kills it, and the pair is passive, i.e. the standby slot is normally
*down* (it only exists during a rollout), so the service is simply gone until someone runs
`mcp-rollout.yml`. A rollout is therefore also the renewal: re-running it with the same
image is a **no-op only while** the active job is `RUNNING`, runs that SIF, answers
`/healthz`, has more than `mcp_rollout_min_remaining` (default 3 days) of walltime left
(`squeue -o %L`) **and** was submitted from the sbatch script that is on disk now (its
sha256 is recorded in `state/sbatch.<slot>`). Otherwise it starts a fresh job in the idle
slot, so **run `mcp-rollout.yml` at least every 2 days** (cron or calendar; shorter than
`mcp_rollout_min_remaining`): each run is a cheap no-op until the job is in its last 3 days,
then it renews it. `-e mcp_rollout_force=true` renews regardless. No timer is installed on
purpose. The only safety net is the Prometheus alert `McpDown` (`sum(up{job="mcp",service="mcp-slurm"}) == 0`
for 2 m, critical; `roles/monitoring/files/mcp-alerts.yml`, installed only while
`mcp_job_enabled`).

## Slot protection

The slots run on shared compute nodes and the ports are not reserved. Another user's job
on a slot's node could bind that port and nginx (as primary, or as `backup` while a
rollout overlaps) would forward OAuth bearer tokens to it. The version check at rollout
and in the no-op test only catches an accidental squatter: `/healthz` returns just
`{"status","version"}` and the version is public, so there is **no per-job nonce** (the
server would have to echo one). What actually closes the hole is a Slurm reservation for
the `mcp` account on both slot nodes (`mcp_slurm_reservation`) or `--exclusive`
(`mcp_slurm_exclusive`); neither stops non-Slurm processes (ssh sessions). Both are
optional so the guessed first setup still works, but while neither is set every rollout
prints `WARNING ... NOT protected` (twice), and `mcp_require_slot_protection: true` turns it
into a failure. Set one of them, then require it, before the cutover.

## Node firewall

`tasks/firewall.yml` runs on each slot's node. It finds the interface that routes to the
head (`ip route get <head_ip>`), asks firewalld for that interface's zone
(`--get-zone-of-interface`, falling back to the default zone if the interface is in none)
and applies both rules to **that zone**. Rich-rule priorities need firewalld >= 0.9.
`rule priority=-10 source head_ip port
<port>/tcp accept` plus `rule priority=0 port <port>/tcp reject`. Both rules are needed:
the compute zone may be `trusted`, where an unlisted port is open. The head is also
where Prometheus scrapes from, so one rule covers nginx and metrics. The nodes are
stateless Warewulf nodes, so the rules do not survive a reboot or reimage. Therefore
**every rollout and rollback re-asserts them on the target node before `sbatch`**
(step 0): the rules are applied (idempotent), then read back with
`firewall-cmd --zone <z> --query-rich-rule '<rule>'`, and the play fails unless firewalld
confirms both. (`--check` prints the rules that are missing.) `playbooks/mcp.yml` does the
same for both slot nodes. A *running* job whose node rebooted is gone with the node
anyway; the next rollout restores both. Follow-up: bake the rules into the node overlay.

## Rollout

`site.yml` is safe with `mcp_job_enabled: true` and **no** pins: the converge then skips
the image (it prints that it did) and still converges the account, directories, secrets
checks and sbatch scripts; the pin assert (`mcp_image_pinned`) is in
`playbooks/mcp-rollout.yml`, which refuses to start without the pins. With the switch
`false` site.yml skips the role entirely and the monitoring role renders only the legacy
target (it asserts at least one target exists).

```sh
cd ansible
ansible-playbook playbooks/mcp.yml --check --diff            # surroundings + firewall
ansible-playbook playbooks/mcp-rollout.yml --check --diff    # prints the plan, submits nothing
ansible-playbook playbooks/mcp-rollout.yml -e mcp_source_commit=<40-hex> -e mcp_builder_digest=... -e mcp_runtime_digest=...
```

0. ensure the target node's firewall (below); 1. converge the role (image, scripts); 2. `sbatch` in the idle slot with `MCP_SIF`;
3. wait for state `RUNNING` then `GET http://<node>:<port>/healthz` = 200 **and** the
reported `version` equal to the image's commit12, asked **from the head** (the only
host the firewall admits; nginx's `/nginx-healthz` is static and proves nothing about the backend; `/healthz` through nginx is proxied);
4. rewrite the upstream (new = primary, old = `backup`), `nginx -t`, **reload** (never
restart: long-lived SSE); 5. record state (**before** the cancel, so a failed cancel
never leaves state naming the wrong slot), `scancel` the old job if squeue still shows it
(a cancel that then fails fails the play), and rewrite the upstream once more so it
lists **only the live slot** (a `backup` line for a cancelled slot would hand requests
and bearer tokens to whoever takes that port), `nginx -t`, reload.
Any failure before step 4 cancels the new job, restores the exact previous
`upstream.inc` (also on a first rollout with no active slot, from
`upstream.inc.pre-rollout`) and leaves the old job alone. A job that reaches a terminal
state while the play waits for `RUNNING` fails the rollout at once. A failure *after* the switch does not cancel anything (the new
job is live); the play says so and the state files must be reconciled by hand
(`squeue -u mcp`, compare with `active_slot`). Re-running is a no-op only while the active job is RUNNING, healthy, on the same image,
has more than `mcp_rollout_min_remaining` walltime left and its sbatch script is unchanged
(see "The job"); the play prints why it is rolling out otherwise. `--check` changes nothing.

**One at a time.** A rollout or rollback holds `state/lock` (an atomic `mkdir` with a
`holder` file) for the whole play and releases it on success and on failure. A second run
fails at once, naming the holder; it never waits and never takes over. If a run was killed
(`kill -9`, lost connection) the lock stays: confirm with `squeue -u mcp` and `pgrep -f
ansible-playbook` that nothing is running, then `sudo -u mcp rm -r <mcp_state_dir>/lock`.
`--check` takes no lock but fails if one is held.

**Which slot is active** is derived, not trusted from one file. The rollout reads
`state/active_slot`, the primary (non-`backup`) server in `upstream.inc` and
`squeue -u mcp`, and refuses to run unless they agree: the state names a slot, nginx's
primary is that slot, and a queued `mcp-<slot>` job carries the id in `state/job.<slot>`.
A dead active job is allowed (walltime expiry is the recovery case). Missing state,
or any disagreement, fails with the values it saw. Two explicit overrides exist:

- `-e mcp_rollout_active_override=none`: first rollout. Requires that no `mcp-*` job is queued
  (upstream still the loopback seed).
- `-e mcp_rollout_active_override=<slot>`: recovery after lost or wrong state; you assert
  that slot serves, and its job id is taken from `squeue`.

A state file that exists but cannot be read (permissions, I/O) also fails the play; only
"No such file" reads as empty.

## Rollback

```sh
ansible-playbook playbooks/mcp-rollback.yml                      # previous image
ansible-playbook playbooks/mcp-rollback.yml -e mcp_rollback_sif=<path to a SIF>
```

The old job was cancelled at the end of the last rollout, so rollback is a rollout of
`state/previous_sif`: start it in the idle slot, health-check, switch the upstream back,
cancel the bad job. The SIF is still on disk and still digest-verified. Rolling back
twice swaps between the two images. To abandon the Slurm job entirely, see the
checklist's last item.

## SSE and nginx

`/mcp` holds a server-to-client SSE stream with 15 s keepalives: `proxy_buffering off`,
`proxy_cache off`, `gzip off`, `proxy_read_timeout`/`send_timeout 3600s`,
HTTP/1.1 with `Connection ""`. `proxy_next_upstream` retries once on connect
error/timeout/502/503 (nginx does not replay POSTs). `/healthz` is proxied to the backend (short timeouts; 502 while no job answers); `/nginx-healthz` is the static nginx-only probe.
A stream cut by a job dying is not resumable by nginx; the client must reconnect (this is
exactly what step 3 below verifies).

Rollback refuses to run when `previous_sif` (or `mcp_rollback_sif`) is empty, contains a
comma or a space, equals the image that is already active, or when the SIF or its
`.sha256` sidecar is missing.

## Cutover checklist

Steps marked **USER-RUN** are not performed by tooling and need the user present.

1. Review: `playbooks/mcp.yml --check --diff` and `mcp-rollout.yml --check --diff` on the head show the expected plan. Static checks already run on this branch: `--syntax-check`, `ansible-lint`, `shellcheck` on the rendered sbatch; none of it replaces the on-head `--check`.
2. **USER-RUN, staging (`test-mcp`)**: set up the slots/secrets for the test stage, converge, roll out, then:
   - the smoke script from plan Task 0.3: `MCP_ACCESS_TOKEN=... go-assistant-mcp/scripts/smoke_client.sh https://<test host>` exits 0 (healthz 200, `tools/list` >= 1 tool);
   - kill the job mid-SSE: hold an SSE GET open (`curl -N -H 'Authorization: Bearer ...' -H 'Accept: text/event-stream' .../mcp`), `scancel` the active job, confirm the stream ends and the **client reconnects** to the standby/new job (Review Focus 5);
   - rollback drill: roll out a second image, `mcp-rollback.yml`, confirm the previous image and upstream are back and `/healthz` is 200.
3. **USER-RUN, production cutover, user present**: confirm the secrets file is complete and **rotated** (nothing restored from the pre-rebuild host); `mcp-rollout.yml` with `-e mcp_job_enabled=true` and the image pins (the playbook refuses to run without them); the first rollout's upstream swap replaces the loopback seed, so clients move from the systemd unit to the job at the reload. Immediately stop (do not delete) the old `mcp-standalone` user unit. **Then commit `mcp_job_enabled: true` and the pins (`mcp_source_commit`, `mcp_builder_digest`, `mcp_runtime_digest`, or `mcp_oci_ref`) to `group_vars/all/main.yml`** (reviewed PR). Until you do, the next `site.yml` converges with the switch off: the role is skipped, the `mcp` scrape targets for the slots and `McpDown` are removed while nginx still fronts the job.
4. **USER-RUN, soak**: keep the old unit **stopped but intact** (binary, snapshots, env) for rollback until a day of clean `mcp_tool_calls_total` growth on the job targets (`increase(mcp_tool_calls_total{service="mcp-slurm"}[1h]) > 0` and no error spike). Then set `mcp_scrape_legacy: false`.
5. Retire `go-modules/scripts/deploy_mcp_standalone.sh` and `Dockerfile.mcp` (separate change, after the soak) and record the cutover date in `mcp-lc-binbase.md`.

Emergency return to the systemd unit: start the user unit, put the seed upstream back
(`cp` the nginx role's `mcp-upstream-seed.inc` to `/etc/nginx/mcp/upstream.inc`, `nginx -t`, reload), `scancel -u mcp`.

## Assumptions to confirm before a real converge

Everything below was chosen without access to the cluster and is **unverified**:
slot nodes `kvm-node-3`/`kvm-node-4` and ports `8181`/`8182` (free? on the compute partition
and not drained?); partition `compute`; `2` CPU / `4G` / 7 days; `/opt/ohpc/pub/mcp` as a
BeeGFS path writable by the head and readable by the nodes; the `mcp` account existing with
the same uid on the nodes (the users overlay) and having a Slurm association; `apptainer build
--fakeroot` being permitted for that account; firewalld running on the nodes; the deploy key
for `git@github.com:metabolomics-us/go-modules.git` being usable by `mcp` (else use `pull` mode);
the required key names in `mcp_required_env_keys` matching the server's real env (names of
`MCP_READER_DATABASE_*`, `MCP_OAUTH_*`, `MCP_RESOURCE_URI` are from the design doc; `MCP_RESOURCE_HOSTS` is from the go-assistant-mcp README and must be in `mcp.env` before converge; `MCP_SQL_POOL_MAX` from the task).

Added in the review round (also unverified):

- **ansible-core floor**: 2.14 on the head (`meta: end_role` was removed for this reason).
- **Node NIC zone**: the node's fabric NIC is in one firewalld zone, and firewalld >= 0.9
  (rich-rule `priority`) is installed on the nodes.
- **Container build**: `mcp` has subuid/subgid ranges for `--fakeroot`; the builder stage
  can reach the Go module proxy and any private modules (network or a vendored copy);
  apptainer is installed on the head and on the slot nodes.
- **Runtime**: binding a file over `/run/secrets` works with `--containall --writable-tmpfs`;
  the server shuts down gracefully on SIGTERM and the trap forwards it under apptainer.
- **Name resolution**: nginx on the head resolves the slot node names to the nodes' fabric
  addresses (and the firewall's `head_ip` is the address the nodes see the head as).
- **Accounts and filesystem**: `become_user: mcp` works although its shell is `nologin`;
  `/opt/ohpc/pub` permissions let the `mcp` account create `mcp_root`; `scancel` of an
  already finished job exits non-zero (the rollout tolerates it).

**NOT run**: the `apptainer build`, `sbatch`, `nginx -t` and firewalld paths were never
executed (none of the tools exist where this was prepared). Only syntax-check, lint,
template rendering, `shellcheck` and local tests of the env loader were run.
