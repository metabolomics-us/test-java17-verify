# LC-BinBase MCP Runbook (go-assistant-mcp standalone)

Operational runbook for the **LC-BinBase MCP server** — the Model Context Protocol
endpoint at **`https://mcp.metabolomics.us/mcp`** that powers the LibreChat
"binbase" assistant. It answers questions about LC-BinBase jobs, samples, and
pipeline state by running authorized, read-only queries against the production
Postgres and exposing diagnostic tools to the LLM.

The service binary and its rollout script live in the **`go-modules`** repository
(`go-assistant-mcp/`); this repository (fiehnlab-slurm-cluster) owns the **host
side** — the nginx vhost (`ansible/roles/nginx/files/conf.d/mcp.conf`), the
Prometheus scrape job (`ansible/roles/monitoring/templates/prometheus.yml.j2`),
and the head node the service runs on. This runbook spans both.

> **2026-09-25:** the production host (`whiteale` / `kvm-node-12`) was
> **compromised** and is being rebuilt. Everything below describes the target
> design; after the rebuild, deploy **fresh from a clean build** — never restore
> from the old host's snapshots (see [Incident response](#incident-response)).

> **Slurm-job hosting:** the replacement deployment (Slurm job in Apptainer behind nginx, Ansible-owned) is described in [mcp-slurm-deploy.md](mcp-slurm-deploy.md). It is off until the cutover there is done; this runbook describes the current systemd unit until then.

## What it is, and where it runs

- **Not the Lambda.** `serverless.yml` maps stage `prod` to
  `https://mcp.metabolomics.us/mcp`, but **no `go-assistant-mcp-prod-mcp` AWS
  function exists.** Production is a plain Go binary (`go-assistant-mcp/cmd/server`)
  at `~/bin/mcp-standalone` on `whiteale` (`kvm-node-12`, `128.120.143.172`), under a
  **user systemd unit** `mcp-standalone`. `serverless deploy --stage prod` would stand
  up a stack that is **not** how production runs — do not run it for prod.
- **Fronted by nginx** on the same host: TLS on 443 → `127.0.0.1:8180`
  (`ansible/roles/nginx/files/conf.d/mcp.conf`). The nginx vhost answers only for
  `mcp.metabolomics.us`; unmatched hosts fall through to the default server.
- **Consumed by LibreChat** (docker container `LibreChat` on `fry`,
  `/opt/librechat`), which calls `/mcp` with the user's OIDC access token.

## Architecture

| Component | Where | Notes |
|---|---|---|
| `mcp-standalone` binary | `~/bin/mcp-standalone` on `whiteale` | `go-assistant-mcp/cmd/server`, built `linux/amd64`, CGO off |
| `mcp-standalone` unit | `systemctl --user mcp-standalone` on `whiteale` | binds `127.0.0.1:8180` (`MCP_LISTEN_ADDR`); env from `~/.config/mcp-standalone/env` |
| nginx vhost | `mcp.metabolomics.us:443` → `127.0.0.1:8180` | TLS; `proxy_buffering off`, `proxy_read_timeout 3600s` (SSE keepalives); access log `/var/log/nginx/mcp.access.log` |
| Auth | OIDC/Cognito bearer token on `/mcp` | verifier in `go-assistant-mcp/auth/`; required scope `mcp/read`; resource server identifier is the literal `mcp` (see `go-assistant-mcp/docs/cognito-runbook.md`) |
| Data | `hazy.fiehnlab.ucdavis.edu:6432`, db `carrot-prod` | **read-only** query role `lcb_readonly`; principal role `binbase`. `hazy` is a scrape/query target, never a managed host of this repo |
| Resolver LLM | `llm.metabolomics.us` (InferWeave gateway, `fry`) | `deepseek` model; key `MCP_RESOLVER_LLM_API_KEY` in the env file (rotated) |
| Embeddings | `https://llm.metabolomics.us/v1/embeddings` → nginx → Ollama `bge-m3` on `fry` | 1024-dim; **no key needed** |
| Monitoring | Prometheus `127.0.0.1:9090` (job `mcp`), Grafana `192.168.5.31:3000` | `/metrics` served on `:8180`, unauthenticated, outside the OAuth `/mcp` route; dashboard `librechat-mcp` |

**Timeouts that matter** (set in the env file / build): resolver `llmTimeout` 40s,
`embeddingTimeout` 10s, `queryStatementTimeout` 25s, `expansionMaxTokens` 2000, DB
pools `MaxConns` 8 / `MinConns` 2. LibreChat's MCP client timeout is **120s**
(`binbase` + `binbase-27b` modelSpecs in `/opt/librechat`). Measured end-to-end
`lcb_resolve_concept` ≈ 20s; individual `lcb_*` tool calls are typically sub-second.

## Deploy / re-deploy (fresh from a clean build)

The sanctioned path is `go-modules/scripts/deploy_mcp_standalone.sh`. It builds
`linux/amd64` (stamped with the git SHA), ships beside the running binary,
**snapshots** the current one, moves the new one in, restarts the `--user` unit,
then **proves the service answers** `/healthz` — and **rolls back to the snapshot**
if the health check fails. It keeps the three most recent snapshots.

```bash
# from a CLEAN checkout of go-modules at origin/main (so the version stamp is correct):
git -C go-modules checkout origin/main   # or a dedicated worktree
# REMOTE_HOST defaults to a stale FQDN in the script; pass the host's current name:
REMOTE_HOST=<mcp-host> bash go-modules/scripts/deploy_mcp_standalone.sh

# preview without touching the host:
DRY_RUN=true REMOTE_HOST=<mcp-host> bash go-modules/scripts/deploy_mcp_standalone.sh
```

Key behaviors to know:

- **Health check uses `/healthz`, not `/mcp`.** Anonymous `GET /mcp` now returns
  401 (the SSE stream requires auth), so a health probe on `/mcp` would always
  "fail" and auto-roll-back every deploy. `/healthz` is served ahead of the
  authenticated route and returns `200 {"status","version"}` with no credentials.
  The script probes `https://mcp.metabolomics.us/healthz`, which nginx **proxies to the
  backend** (`mcp.conf`), so a dead or disabled backend gives 502 and the script rolls
  back, as intended. (`/nginx-healthz` answers 200 from nginx alone and must not be used
  as a deploy gate.)
- **The version is stamped into the binary** (`main-<sha>-<date>`, `-dirty` if the
  tree has uncommitted changes). Deploy from a clean tree so the stamp matches what
  actually runs; `/healthz` reports `MCP_BUILD_VERSION` (env wins if set, else the
  linked stamp).
- **The env file is not deployed by the script.** `~/.config/mcp-standalone/env`
  holds the secrets (DB passwords, LLM key, OAuth config, pool sizes). After a host
  rebuild or a credential rotation you must (re)create it manually, then
  `systemctl --user restart mcp-standalone`.

### Environment file (`~/.config/mcp-standalone/env`)

The keys the server reads (see `go-assistant-mcp/cmd/server/main.go`):

- **DB:** `LCB_QUERY_DATABASE_{HOST,PORT,USER,PASSWORD,DATABASE,SSLMODE}`
  (query role `lcb_readonly`), `MCP_EVIDENCE_DATABASE_{HOST,PORT,USER,PASSWORD,DATABASE,SSLMODE}`.
  `MCP_ACCESS_DATABASE_{HOST,PORT,DATABASE,USER,PASSWORD,SSLMODE}`: the pool of the
  `request_access` tool (role `mcp_gateway_access`: reads the access catalog, inserts
  pending requests and their mail rows, nothing else; go-modules
  `docs/specs/2026-12-16-mcp-access-self-service-design.md` section 6). Optional:
  without it the gateway does not list `request_access` and `my_access` points to the
  portal. Operator-supplied like the other DB keys; the password never goes in this repo.
- **OAuth:** `MCP_OAUTH_ISSUER`, `MCP_OAUTH_JWKS_URL`, `MCP_OAUTH_CLIENT_IDS`,
  `MCP_RESOURCE_URI`, `MCP_ALLOWED_ORIGINS`.
  `MCP_RESOURCE_HOSTS` must list every hostname nginx serves this backend under
  (`mcp.metabolomics.us,lcb.mcp.metabolomics.us`). Entries must be bare
  hostnames: no scheme, port or path, or the server refuses to start. The server
  then names `https://<host>` plus the path of `MCP_RESOURCE_URI` as the RFC 9728
  resource and challenge metadata URL for each listed host; without it every
  host advertises `MCP_RESOURCE_URI`, and Claude Code connecting to
  `lcb.mcp.metabolomics.us` fails with "Protected resource ... does not match
  expected". The go-modules commit pinned by `mcp_source_commit` must include
  `MCP_RESOURCE_HOSTS` parsing (go-modules #2643, `4ad2e010c`, or later).
  **Deploy order:** the `mcp` role now requires this key in
  `mcp_required_env_keys`, so add it to the live `<mcp_root>/secrets/mcp.env`
  before running `site.yml` or the rollout playbook; otherwise converge and job
  start (exit 78) fail.
- **LLM resolver:** `MCP_RESOLVER_LLM_URL`, `MCP_RESOLVER_LLM_API_KEY`, `MCP_RESOLVER_LLM_MODEL`.
- **Embeddings:** `MCP_EMBEDDING_URL`, `MCP_EMBEDDING_MODEL`, `MCP_EMBEDDING_API_KEY` (unused for Ollama).
- **Pools / misc:** `MCP_QUERY_POOL_{MAX,MIN}CONNS`, `MCP_EVIDENCE_POOL_{MAX,MIN}CONNS`,
  `MCP_LISTEN_ADDR` (`127.0.0.1:8180`), `MCP_BUILD_VERSION`, `MCP_FLASHEIC_URL`,
  `MCP_COMPOUND_PLACEHOLDER_PREFIXES`.

> **Secrets are never in this repo or this file's committed form.** DB passwords and
> the LLM key rotate on credential events; after rotation, update the env file on the
> host and restart the unit. Do not paste secrets into the repo, a PR, or a runbook.

## Operations

### Health + version

```bash
curl -s https://mcp.metabolomics.us/healthz     # -> {"status":"ok","version":"main-<sha>-<date>"}; 502 when the backend is down
curl -s https://mcp.metabolomics.us/nginx-healthz  # nginx only: {"status":"ok","source":"nginx"}
```

### Logs (on whiteale)

```bash
systemctl --user status mcp-standalone                    # on the host (SSH in first)
journalctl --user -u mcp-standalone -n 100 --no-pager     # on the host
tail -f /var/log/nginx/mcp.access.log                     # request-level (no auth headers)
```

### Metrics / dashboards

- **Prometheus** job `mcp` scrapes `127.0.0.1:8180/metrics` every 15s
  (`ansible/roles/monitoring/templates/prometheus.yml.j2`). Per-tool series:
  `mcp_tool_calls_total{tool=...}` and `mcp_tool_duration_seconds_{sum,count}{tool=...}`.
- **Grafana** dashboard **`librechat-mcp`** (see [monitoring.md](monitoring.md) for how
  to reach Grafana). Watch: tool call volume, p95 tool latency, error rate, and DB pool
  saturation. A sudden drop in `mcp_tool_calls_total` with the host still pingable is
  the signature of the wedge below, not of "no traffic".

### Reading a zero-row result (the 2026-09 visibility fix)

`list_jobs` / `list_samples` responses now carry a **`scope` block** and a
**`signal`** so an empty result is self-diagnosing instead of being read as
"nothing is running":

- **`scope`** — the resolved authorization scope: `principal_id`, `app_role`,
  `has_job_read`, `job_read_grant_count`, `labs`, `scope_source`
  (`app_admin` | `job_read_grants` | `none`), `empty`.
- **`signal: "SCOPE_EMPTY"`** — the caller holds no `job.read` capability at all, so
  *any* zero-row result is an authorization/scope problem, not an empty set.
- **`signal: "NO_MATCHING_ROWS"`** — scope is non-empty but nothing matched; the
  summary names likely causes (window too short for a long-running job, state filter
  excludes the current state, or the job is not visible to this caller) and next steps.
- **`final`** is a valid state filter (`{notified, finished, failed}`) — use it for
  "everything that reached a terminal state". Unknown states return
  `UNKNOWN_STATE` listing the valid set.
- **`window`/`since`/`until`** match executions that **started or finished** inside the
  window (not just execution start), so a long job that finished recently is returned
  by a short window.
- **`app_admin` reads ground-truth evidence** regardless of per-study grants, so a
  verified admin sees jobs even without a `study_access_grant` for their study.

## Troubleshooting

### The host wedges: service, SSH, and metrics all time out; host still pingable

Observed signature: `healthz` and `/metrics` return nothing (HTTP `000`, ~6–8s),
`ssh` to the host fails (locally and via a hop), but `ping` succeeds and TCP 22/443
are open. It does **not** self-recover within the LLM timeout (a hung call should have
released by ~40s). This is a **host-level resource stall** (CPU/mem/OOM or a stuck
syscall) or nginx upstream keepalive exhaustion by stuck connections — **not** a bug in
the MCP binary. The MCP's own design gap (a single stuck DB op can wedge the whole
process; bounded concurrency + context timeouts on DB `Acquire` are not yet added)
makes it vulnerable to this.

Response: treat it as a host problem. Check the host (console/IPMI if SSH is dead),
look at load/OOM (`dmesg`, `journalctl -k`), and restart the unit (or the host). Verify
recovery with `/healthz` over HTTPS and a growing `mcp_tool_calls_total`.

### `list_jobs`/`list_samples` return 0 rows when jobs clearly ran

Worked example from the 2026-09 incident. In order:

1. Read the **`scope` block** and **`signal`** in the response. `SCOPE_EMPTY` → the
   caller has no `job.read`; fix grants. `NO_MATCHING_ROWS` → scope is fine, the
   filters excluded the rows.
2. Confirm the caller's identity resolves to the expected `app_role`/grants (the
   `scope` block tells you).
3. Recall the three gates on `list_jobs`: (a) an execution row must exist
   (`node_message_execution`), (b) the capability predicate (`app_admin` or a
   `job.read` grant), (c) an active `study_access_grant` evidence predicate — which
   `app_admin` now bypasses. A job with no execution row is invisible to the list by
   design.
4. Check the **window** semantics (start **or** finish in window) and the **state**
   filter (`final` for terminal states).
5. Cross-check with `queue_summary` / `lcb_query` — if those show live activity but
   `list_jobs` shows none, the gate is (b) or (c), i.e. authorization, not "no jobs".

### Stopping the service — do NOT `pkill -f` the binary name

A production incident was caused by `pkill -f mcp-standalone` matching more than
intended. **Kill by PID or by port, never by process-name pattern:**

```bash
# find and stop by PID:
pgrep -af 'bin/mcp-standalone'            # inspect FIRST
kill <PID>
# or restart the unit (preferred):
systemctl --user restart mcp-standalone
```

### Deploy auto-rolled-back

The script rolls back when `/healthz` isn't 200 within 30×2s after restart. Read the
journal before retrying (`journalctl --user -u mcp-standalone -n 50`): usually a bad
env file (a rotated password that wasn't updated, a wrong `MCP_LISTEN_ADDR`), not the
binary. The previous binary is restored; fix the env, then re-run the deploy.

## Incident response

### Host compromise (the 2026-09-25 event)

The production host held **all** the service's secrets. Treat every one of these as
exposed and rotate, in this order:

1. **DB passwords** — the `lcb_readonly` and `binbase` roles on `carrot-prod`
   (`hazy:6432`). Rotate, then update the host env file.
2. **LLM resolver key** (`MCP_RESOLVER_LLM_API_KEY`) — revoke + reissue at the
   InferWeave gateway.
3. **OAuth client** — rotate the Cognito/MCP client secret if it was in the env file
   (the resource server + client are hand-managed; see
   `go-assistant-mcp/docs/cognito-runbook.md`).
4. **SSH** — audit + replace `authorized_keys` on the host; re-issue the deploy key
   used from the control host.
5. **Woodpecker forge tokens / api / agent secrets** — CI ran on this host (it is the
   Slurm head node); see the cluster rotation work.

Then **rebuild the host and deploy fresh from a clean `origin/main` build**.
**Do not restore the old `~/bin/mcp-standalone.prev-*` snapshots** — they live on the
compromised host and may be tainted. Re-create `~/.config/mcp-standalone/env` with the
rotated values.

## Not yet done (follow-ups)

- **Bounded concurrency + context timeouts on DB `Acquire`** in `go-assistant-mcp` —
  the design gap that lets one stuck op wedge the whole server (see "The host wedges").
- ~~`/healthz` served directly by nginx~~ — decided against: `/healthz` is **proxied** to the
  backend (a static 200 hid a dead job from the deploy script); the nginx-only probe is
  `/nginx-healthz` (`mcp.conf`).
- **Alerting** — the `mcp` scrape job feeds dashboards only; no Alertmanager channel
  yet (cluster-wide gap, see [monitoring.md](monitoring.md)).
- **Live re-run of the job-visibility acceptance case** against `carrot-prod` once the
  rebuilt host + rotated creds are in place (`list_jobs(state=["final"], window="24h")`
  must return the known jobs, with the `scope` block visible).
