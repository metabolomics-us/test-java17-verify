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
| Secrets | none: no EnvironmentFile, no vault entry |

The portal probes `https://specdenoise.mcp.metabolomics.us/healthz` (`mcp_portal_servers`).

## Not reproducible from Ansible: the code tree

`/opt/specdenoise-service/app` and `venv` are symlinks into a `.candidate-<sha>.<rand>` directory (live:
`.candidate-27e5911.MtVV4A`, app = a checkout of `https://github.com/metabolomics-us/specdenoise.git` at
`232cac6`, venv = Python 3.11 with the repo's `requirements.txt`). It was installed by hand; there is no deploy
script, no Woodpecker hook and no deploy key. `.rollback-before-232cac6.*` is the previous tree. Until a
CI hook exists (the studyinterface/meta pattern), a rebuild is: clone the repo into a new candidate directory,
`python3.11 -m venv venv && venv/bin/pip install -r requirements.txt`, link `app` and `venv`, then
`systemctl start specdenoise-service specdenoise-mcp`. On a head without the tree the role installs and enables
both units but does not start them, and says so.

## Operate

- Logs: `journalctl -u specdenoise-service -u specdenoise-mcp`; nginx `specdenoise*.log`.
- Converge: `cd ansible && ansible-playbook site.yml --tags specdenoise_deploy --limit kvm-node-12 --check --diff`.
