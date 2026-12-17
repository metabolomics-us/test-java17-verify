# slurm-mcp on the head (slurm.mcp.metabolomics.us)

MCP server and credential website for the lab's Slurm clusters (repo metabolomics-us/slurm-mcp,
spec `docs/specs/2026-12-15-slurm-mcp.md` there). Users store their cluster username and SSH key on
the website; keys are sealed in the browser and stored under KMS envelope encryption. Same deploy
pattern as studyinterface (docs/runbooks/mcp-studyinterface.md); Python 3.12 venv.

| What | Value |
|---|---|
| Role | `roles/slurm_mcp_deploy` (site.yml tag `slurm_mcp_deploy`) |
| Service | `slurm-mcp.service` as user `slurm-mcp`, 127.0.0.1:8087, tree `/opt/slurm-mcp` |
| State | `/var/lib/slurm-mcp/credentials.db` (0700 dir; ciphertext + KMS-wrapped data keys only; in normal backups) |
| Config | `/etc/slurm-mcp/env` (no secrets), `/etc/slurm-mcp/aws-credentials` (0400 slurm-mcp; NOT in backups), `/etc/slurm-mcp/seal-key.json` (KMS-wrapped, created by the first deploy) |
| Website login | `oauth2-proxy-slurm-mcp.service`, 127.0.0.1:4184, Cognito client `mcp-slurm-web` (7vg12ad7drr4c1rmgjeoc9or9p) |
| vhost | `roles/nginx/files/conf.d/slurm-mcp.conf`, cert HTTP-01 (`roles/certbot`) |
| Access | Cognito lab pool, groups `mcp-slurm`, `mcp-slurm-execute`, `Administrators`. Through the mcp.metabolomics.us gateway, `slurm_cancel_job` is tier execute (`mcp-slurm-execute` or `Administrators`; tier mapping in wcmc-mcp manifest.yaml, metabolomics-us/wcmc-mcp#64, live since 2026-12-17); directly on slurm.mcp every admitted user can cancel their own jobs where their per-cluster "allow cancel" switch is on |
| KMS | `alias/slurm-mcp` (us-west-2, rotation on); IAM user `slurm-mcp-kms` limited to context `service=slurm-mcp` |
| CI deploy | Woodpecker secret `slurm_mcp_deploy_ssh_key` (push only) -> forced command `deploy <sha>` |

## First-time setup (done 2026-12-15, in this order)

1. AWS (controller credentials): KMS key + alias, IAM user + inline policy + access key, Cognito
   group `mcp-slurm` (also in `mcp_cognito_groups`) and app client `mcp-slurm-web`. The
   `mcp-slurm-execute` group (added 2026-12-17) is created with `--tags mcp_cognito_groups`.
2. Vault: `vault_slurm_mcp_aws_access_key_id`, `vault_slurm_mcp_aws_secret_access_key`,
   `vault_slurm_mcp_oidc_client_secret`, `vault_slurm_mcp_oauth2_cookie_secret`,
   `vault_slurm_mcp_deploy_ci_ssh_key`.
3. DNS: `--tags mcp_dns` (slurm.mcp is in `mcp_dns_hosts`).
4. Converge on the head: `--tags slurm_mcp_deploy`, then `--tags certbot`, then `--tags nginx`.
5. Woodpecker + GitHub deploy key: `--tags woodpecker_deploy_repos,github_deploy_keys`.
6. Merge to main of slurm-mcp -> deploy. Verify: `/healthz` 200, unauthenticated `POST /mcp` 401,
   `/` redirects to the Cognito login, `/.well-known/slurm-mcp-seal-key.json` 200.

## Operate

- Logs: `journalctl -u slurm-mcp`, `journalctl -u oauth2-proxy-slurm-mcp`; deploy logs `/var/log/slurm-mcp-deploy/`.
- Manual redeploy of a commit on main: `sudo /usr/local/sbin/slurm-mcp-deploy <sha>`.
- A user's key is never readable on the head: the DB holds ciphertext, decryption needs KMS with that
  user's `sub` and the cluster in the encryption context. Every decrypt is in CloudTrail.
- Revoke one user's access: the website's Administration page (delete credential), or remove them
  from every allowed group: `mcp-slurm` and `mcp-slurm-execute` (either one admits them). Revoke all: disable the IAM access key of `slurm-mcp-kms` (nothing decrypts).
- hive: the service follows HPCCF's agent rules (one command per user, paced logins); if HPCCF
  complains, stop the service first, then investigate.
