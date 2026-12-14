# Acceptance contract - CI download cache (and the gose Maven port)
Source: owner messages 2026-12-10 ~22:50-23:10 PST ("can we have some cache on the ci system, to avoid
download the same data over and over", "if we download node 5k times a day, this would be bad",
"do all of these ... fine with something like nexus and also happy to port the outdated maven nexus
from gose", "all of this needs to be in the slurm cluster ansible repo so we can always easily
resetup the whole system").   Owner: berlinguyinca
Target: repo metabolomics-us/fiehnlab-slurm-cluster, branch feat/ci-cache; runner wiring in
metabolomics-us/woodpecker-slurm (pinned by woodpecker_slurm_version). Deploy host: whiteale head
kvm-node-12 (192.168.5.31), the host that already runs ci.metabolomics.us, nginx and the docker
compose services (insight, flasheic, ...), verified with `docker ps` on 2026-12-10.
Reference to match: existing head service roles (insight_deploy: compose project under /opt,
handlers, runbook), nginx + certbot roles for public names, vault for secrets.

Tool choice: Nexus Community Edition caps usage (100k-200k requests/day; writes blocked after a grace
period) and a cache writes on every first download, so uncapped open-source tools are used instead,
one per format: CNCF Distribution registry (pull-through), Verdaccio (npm), proxpi (PyPI), Athens (Go),
Reposilite (Maven proxy + hosted lab repos), nginx proxy_cache (plain downloads). Every config key
comes from that tool's own docs/source, cited in the role.

## Criteria
| # | Criterion | How it is verified | Status |
|---|---|---|---|
| A1 | One Ansible role (`ci_cache`) deploys every cache service on the head; re-running changes nothing | `ansible-playbook site.yml --tags ci_cache` twice; second run `changed=0` | PASS 2026-12-11: converge from main 1156e15 ok=38 changed=22; second run ok=25 changed=0; 7 containers healthy, bound to 192.168.5.31 only |
| A2 | Docker Hub images pulled through the cache, fetched upstream once | pull a pinned image twice from a compute node via the mirror; registry log shows one upstream fetch, blob present in storage | PASS: alpine:3.20 amd64 layer via :18590 twice (0.4s, 0.1s), sha256 = digest 25f1d6b1951a, blob present in /var/lib/registry inside the container |
| A3 | ghcr.io images through the cache | same as A2 for a ghcr image | PASS: ghcr oras-project/oras:v1.2.0 layer via :18591 twice, sha256 = digest 4f4fb700ef54, blob in registry storage |
| A4 | npm packages through the cache | `npm install` of a pinned package with the registry set; tarball present in Verdaccio storage; second install served without upstream fetch | PASS: npm install lodash@4.17.21 (node:22-alpine) 6.4s then 2.0s; /verdaccio/storage/data/lodash/lodash-4.17.21.tgz |
| A5 | PyPI packages through the cache | `pip download` of a pinned wheel via the index URL twice; proxpi log/cache shows one upstream fetch | PASS: pip download requests==2.32.3 4.1s then 2.4s; wheel in /var/cache/proxpi |
| A6 | Go modules through the cache | `GOPROXY=<athens> go mod download <module@version>`; module present in Athens storage | PASS: go mod download golang.org/x/text@v0.14.0 8.5s then 1.8s; source.zip in Athens storage |
| A7 | Maven Central through the cache | `mvn dependency:get` of a pinned artifact via the Reposilite mirror; file in its storage | PASS (with the http-blocker override, runbook): mvn 3.9 dependency:get junit:junit:4.13.2 rc=0 twice; jar in Reposilite maven-central storage. Without override: 'Blocked mirror' |
| A8 | Plain downloads (nodejs.org, GitHub releases) through the cache | fetch the Node v22.23.4 tarball twice via the mirror path; second response is a cache HIT and the SHA-256 matches nodejs.org SHASUMS | PASS: node v22.23.4 linux-x64 via :18596 MISS then HIT, sha256 matches nodejs.org SHASUMS256 |
| A9 | Every CI job uses the cache without repo changes | woodpecker-slurm agents export the registry/index/proxy settings (Docker registry-mirrors, npm, pip/uv, GOPROXY, Maven mirror, download mirror var); a real pipeline run shows hits in the cache logs | PASS 2026-12-11: runner 80b733a deployed via hive-failover.yml (#347); first post-update agent (job 15226) logged 'download caches on 192.168.5.31: npm pypi go maven downloads dockerhub'; node 192.168.5.20 fetched GET /index/uv/ (200, 329 KB) from proxpi during a real pipeline, no repo change |
| A10 | A cache outage never breaks CI | agent probes the cache at start and only then sets the variables; with the cache stopped, a pipeline still passes downloading directly | PARTIAL: a cache that is down at agent start is skipped (tests/test_agent_download_cache.py, real local HTTP servers; GOPROXY keeps ,direct). NOT met for an outage during an agent's life (up to 13 h): env is fixed at start, so npm/pip/uv/Maven steps fail until the cache is back or the agent is replaced. Documented in the runbook; no live outage was induced |
| A11 | Cache size is bounded | each service has a size/age limit or cleanup job configured; documented in the runbook | PASS: proxpi 50 GiB and nginx 100g/30d self-evict; ci-cache-prune.service run 2026-12-11 00:57 PST exit 0, measured every capped cache under its cap (maven-central 342 MiB / 80 GiB), services stayed healthy; timer scheduled daily |
| A12 | gose Maven port: lab `releases` and `snapshots` hosted in Reposilite | artifact count and a sample of checksums equal gose's; a known lab artifact resolves through the new URL | PASS: releases 1525/1525 and snapshots 4360/4360 files byte-identical on read-back; thirdparty 115 + legacy 7813 (gose's caches of 32 proxies, 651 metadata files merged) uploaded and 7928/7928 verified; a releases jar fetched via https://maven.metabolomics.us is identical to gose's |
| A13 | Public HTTPS name for the lab Maven repo, deploy credentials in the vault | nginx + certbot roles, Route53 record; `curl https://<name>/releases/...` returns the artifact; anonymous deploy is refused | PASS: DNS (Google+Cloudflare DoH), LE cert to 2027-03-11, http->https 301, /releases/ 200, /maven-central/ and /public/ 403 publicly, anonymous PUT 401, authenticated deploy PUTs (deploy token from vault) succeeded for all 13,813 ported files |
| A14 | CI's maven-settings.xml points at the new repo | woodpecker role renders it from the vault; a Maven CI build resolves lab artifacts | PASS: m2-settings.xml rendered from the vault for the failover agents (#348, 0600, mirror * -> Reposilite /public, http-blocker override); full wcmc build (CI's -pl selection, verify -DskipTests, empty local repo) BUILD SUCCESS in 16:08, all 1451 downloads via ci-cache-public |
| A15 | Rebuildable from git: everything above is in the Ansible repo (role, vars, vault secrets, runbook incl. fresh-host rebuild and data restore) | runbook steps; `grep` shows no hand-made config the role does not own | PASS: role ci_cache, Reposilite repos, nginx/certbot/DNS, vault secrets (tokens, gose snapshot creds, forge tokens), failover runner pin, agent.env and m2-settings now converge from this repo; runbook covers rebuild; woodpecker --check on the head shows changed=0 once #349 lands |
| D1 | It builds | `cd ansible && ansible-playbook --syntax-check site.yml` and `ansible-lint` exit 0 | done 2026-12-10 (local, commit on feat/ci-cache): `ansible-playbook --syntax-check site.yml` rc=0; `ansible-lint --offline roles/ci_cache` (6.12.2 / ansible-core 2.14.18, the CI pin) 0 failures 0 warnings, production profile; full-repo `ansible-lint --offline` inside `make test`: ok; rendered compose passes `docker compose config --quiet`, rendered nginx configs pass `nginx -t` |
| D2 | All local tests pass | `make test` (scripts/test-all.sh); pre-existing macOS-only failures listed and unchanged vs origin/main | done 2026-12-10 (local): new `scripts/test-ci-cache.sh` ALL PASS (152 checks, incl. real `nginx -t`). `make test` still exits 1, with the SAME 18 script failures + shellcheck, byte-identical output, as a run on this worktree at origin/main 2083f8e before any change: beegfs-restart-dropin, bootstrap, cert-expiry-alerts, denoise-mcp-probe, firewall-cluster-zone, hive-observer, hosts-template, insight-deploy-request, network-config, nginx-check-mode, nginx-purge-plan-cmd, prometheus-rules-load, slurm-only-ci, slurm-spack-role, user-wrappers, woodpecker-cron-ensure, ww-node-overlay-add, ww-set-shared-mounts (+ shellcheck warnings in untouched files). 13 of them only lack PyYAML/jinja2 in this Mac's python3 and PASS with ansible's python (incl. firewall-cluster-zone, nginx-check-mode, nginx-purge-plan-cmd, cert-expiry-alerts, the ones reading files this change touches); the other 5 fail identically on origin/main and touch none of these files |
| D3 | CI is green | `gh pr checks` all pass on the last pushed commit | PASS for every merged PR: #344, #345, #346, #347, #348 (gates+secrets green before auto-merge); #349 pending |

## Invariants (owner's standing rules that apply here)
- Everything must be rebuildable from this Ansible repo; no host-only state. Old hardware may die.
- Secrets live in the vault, never "dummy" placeholders; never print secrets; compare by hash.
- Before any Woodpecker deploy/restart: hash-check every server.env secret (DSN, agent, GitHub, GRPC).
- Branch -> PR -> CI green -> auto-merge (`gh pr merge --auto --squash`); never commit to main, never force-push.
- No mocks, stubs or fakes; real services and real downloads in verification.
- Never guess an interface or config key: take it from the tool's docs or source.
- No Docker on bigmac; services run on the whiteale head like the existing compose services.
- Reuse existing infra (nginx, certbot, Route53 zone, vault) - no parallel stacks.
- I own CI infra (coordination freeze); peers may not be granted escalations.

## Out of scope
- Caching for the hive cluster's own agents (different network); later, if wanted.
- Removing gose's Nexus 2 itself (owner decides once the port is verified).

## SpecDenoise portal health probe

Target is the existing MCP portal timer on Whiteale `kvm-node-12`. Use the existing Ansible role and public SpecDenoise MCP health endpoint.

| ID | Criterion | Verification |
|---|---|---|
| SD1 | The portal probe list includes SpecDenoise and preserves the existing probes | Run `scripts/test-mcp-portal.sh` and review the Ansible dry run |
| SD2 | The production timer publishes SpecDenoise as healthy | Check the endpoint, run the existing status unit, and check the generated `status.json` |
| SD3 | Configuration and tests pass before rollout | Check Ansible syntax, run the MCP portal test suite, and wait for green Woodpecker CI |

## Post-merge audit startup

| ID | Criterion | Verification |
|---|---|---|
| AU1 | The push-to-main workflow can reach the notifier with Woodpecker's supported environment | Run the workflow command without an audit credential and verify it reaches the notifier's explicit failure |
| AU2 | Audit credential is available exclusively to push events | Check the workflow binding and Woodpecker event scope. Verify the existing credential against the repository read endpoints. |
| AU3 | The audit runs and publishes genuine findings without recording acknowledgements | Review the post-merge build and tracking issue |
| AU4 | The targeted tests and Woodpecker PR checks pass | Run both audit test scripts and check CI |
