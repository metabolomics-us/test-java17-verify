# meta-mcp on the head (meta.mcp.metabolomics.us)

Meta MCP (metadata normalization) and its browser UI "Meta Review" (repo metabolomics-us/meta-mcp,
private). Reconstructed from the live head on 2026-12-17; before that nothing here was in Ansible.

| What | Value |
|---|---|
| Role | `roles/meta_mcp_deploy` (site.yml tags `meta_mcp_deploy`, `ci`) |
| Service | `meta-mcp.service`, 127.0.0.1:8099, release `/opt/meta-mcp/current` -> `releases/<sha>` (venv + built web UI), user `meta-mcp`, database `/var/lib/meta-mcp/meta.sqlite3` |
| Browser sign-in | `oauth2-proxy-meta.service` (Meta Review Cognito client `mcp_meta_review_client_id`), 127.0.0.1:4194, env `/etc/oauth2-proxy/meta.env` |
| Env | `/etc/meta-mcp/env` (0600): static keys from `meta_mcp_env`, `META_REVISION` (kept from the head), `META_INFERWEAVE_API_KEY` (vault) |
| vhost / cert | `roles/nginx/files/conf.d/meta-mcp.conf`, lineage `meta.mcp.metabolomics.us` in `roles/certbot`; the deploy also installs the vhost from the release (`deploy/whiteale/meta-mcp.conf`) |
| Access | Cognito lab pool, groups `mcp-meta`, `Administrators` (`META_ALLOWED_GROUPS`) |
| Secrets | `group_vars/all/vault_meta_specdenoise.yml`: `vault_meta_inferweave_api_key`, `vault_meta_oauth2_client_secret`, `vault_meta_oauth2_cookie_secret`, `vault_meta_github_read_key` |
| CI deploy | Woodpecker (push to main) -> SSH forced command `deploy <sha>` as `meta-deploy` -> `sudo /usr/local/sbin/meta-deploy <sha>` |

## How a deploy works

`/usr/local/sbin/meta-deploy-request` accepts only `deploy <40 hex>`. `meta-deploy` then reads ONE line
from stdin, the InferWeave model key (`sk-iw-` + 64 hex), fetches `main` of the private repo into
`/var/lib/meta-deploy/source.git` (read-only deploy key `/etc/meta-mcp/github-read`), checks that the sha
is the tip, builds `releases/<sha>` (python3.12 venv from the hash-locked `requirements.lock`,
`npm ci && npm run build` for the web UI), writes `META_REVISION` and `META_INFERWEAVE_API_KEY` into the
env, points `current` at the release, restarts the service and waits for `/healthz` to report the sha.
Any failure rolls the env, the vhost and `current` back. Both wrappers are copied byte for byte from the
head into the role; change them in the role, not on the head.

## Converge and check

    cd ansible && ansible-playbook site.yml --tags meta_mcp_deploy --limit kvm-node-12 --check --diff

Warning: a converge rewrites `META_INFERWEAVE_API_KEY` from the vault and restarts meta-mcp when it differs;
keep the vault copy equal to the Woodpecker secret.

The env templates carry the vaulted secrets (`no_log`, no diff). The role keeps the `META_REVISION` the head
already has, so a converge never downgrades a release.

## Not reproducible from Ansible

- `/opt/meta-mcp/ontology/{ontology,cell-taxonomy}.sqlite3` (about 1 GB): built by hand on 2026-12-15/16 from
  the NCBI taxdump and Uberon with `/opt/meta-mcp/ontology-build/ontology.py` (a release also ships
  `ontology.py` and `cell_taxonomy.py`). `META_ONTOLOGY_REQUIRED=1`, so without the files the service refuses
  to start. The role only reports when they are missing; rebuild with that script and the repo's README.
- The Woodpecker secret holding the private half of `meta_deploy_ci_pubkey` and the repo's activation
  (`/etc/meta-mcp/register-ci.py` was the one-off that did it); the GitHub read-only deploy key is the vaulted
  `vault_meta_github_read_key` (registered on metabolomics-us/meta-mcp already).
- `/usr/bin/python3.12` and `/usr/bin/npm` are head packages; the role asserts they exist.

## Operate

- Logs: `journalctl -u meta-mcp -u oauth2-proxy-meta`.
- Manual redeploy needs the model key on stdin: `printf '%s\n' "$KEY" | sudo /usr/local/sbin/meta-deploy <sha>`.
- Rotate the model key: change `vault_meta_inferweave_api_key` and the Woodpecker secret together; the next
  deploy rewrites the env, a converge rewrites it from the vault.
