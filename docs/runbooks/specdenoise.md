# specdenoise on the head (specdenoise.metabolomics.us, specdenoise.mcp.metabolomics.us)

Spectral denoising from metabolomics-us/specdenoise: a REST API with a web page and an MCP server on the
same package. Reconstructed from the live head on 2026-12-17.

| What | Value |
|---|---|
| Role | `roles/specdenoise_deploy` (site.yml tag `specdenoise_deploy`) |
| REST + web | `specdenoise-service.service`, 127.0.0.1:8310, `MemoryMax=2G`; vhost `roles/nginx/files/conf.d/nginx-specdenoise.conf`, lineage `specdenoise.metabolomics.us` |
| MCP | `specdenoise-mcp.service`, 127.0.0.1:8311 (`--allowed-host specdenoise.mcp.metabolomics.us`), `MemoryMax=1G`; vhost `specdenoise-mcp.conf`, lineage `specdenoise.mcp.metabolomics.us` |
| Config | `/etc/specdenoise-service/config.yaml` (0640 specdenoise; limits, rate limits, CORS; no secrets) |
| Account | `specdenoise` (nologin), caches under `/var/cache/specdenoise` (systemd `CacheDirectory`) |
| Secrets | none for the service (no EnvironmentFile, no vault entry); the CI deploy key is the Woodpecker secret `specdenoise_deploy_ssh_key` |

The portal probes `https://specdenoise.mcp.metabolomics.us/healthz` (`mcp_portal_servers`).

## Code tree and CI deploy

`/opt/specdenoise-service/app` and `venv` are symlinks into a `.candidate-<sha12>.<rand>` directory (a git
checkout of `metabolomics-us/specdenoise` plus a Python 3.11 venv from the repo's `requirements.txt`). Since
2026-12-17 a push to the repo's default branch deploys it the airtable/meta way. The default branch is `main`
(created 2026-12-17 from `work-session`'s tip), which is what the host and the pipeline follow (`specdenoise_deploy_branch`).

1. Woodpecker `.woodpecker/deploy.yaml` (after the `ci` workflow succeeded; `egress: whiteale`) runs
   `ops/ci/woodpecker-deploy.sh`: `ssh specdenoise-deploy@whiteale.fiehnlab.ucdavis.edu deploy <sha>` with the repo
   secret `specdenoise_deploy_ssh_key` (push only; public half `specdenoise_deploy_ci_pubkey`). The account's
   `authorized_keys` holds that key alone, `restrict,from=...,command="/usr/local/bin/specdenoise-deploy-request"`.
2. `specdenoise-deploy` (sudoers: that one command) runs `specdenoise-deploy-run` in a transient unit, log in
   `/var/log/specdenoise-deploy/`. It fetches `origin/main` with the head's read-only GitHub deploy key
   (`/var/lib/specdenoise-deploy/github_ed25519`, pinned `github_known_hosts`) and refuses a sha that is not the tip
   (an older ancestor is "superseded", exit 0; anything else exits 65). Same sha as live: verify only.
3. It builds the candidate as the `specdenoise` account (nothing from the repo runs as root), starts the candidate's
   REST service and MCP server as transient units on fresh ports 18310/18311, and requires REST `/healthz` to report
   the sha, MCP `/healthz` and an MCP `tools/list` that includes `get_capabilities`. Failure leaves production
   untouched.
4. It swaps `app` and `venv` by rename, restarts both units, checks the live ports the same way and, on failure,
   restores the previous links, restarts and re-checks. The previous candidate is kept; only candidates beyond the
   newest three (`specdenoise_deploy_keep`) are pruned. `.rollback-before-*` is never touched.

Manual rollback: point `app` and `venv` back at the older `.candidate-*` (`ln -sfn`, then `mv -T`) and restart both
units. The GitHub deploy key is generated on the head only when absent; register its public half read-only with
`--tags github_deploy_keys` or `gh api repos/metabolomics-us/specdenoise/keys`.

## Operate

- Logs: `journalctl -u specdenoise-service -u specdenoise-mcp`; nginx `specdenoise*.log`.
- Converge: `cd ansible && ansible-playbook site.yml --tags specdenoise_deploy --limit kvm-node-12 --check --diff`.
