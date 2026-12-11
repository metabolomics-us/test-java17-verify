# studyinterface-mcp on the head (studyinterface.mcp.metabolomics.us)

Read-only MCP server for Coreomics submissions (repo metabolomics-us/studyinterface-mcp).
Same pattern as minix/gcbinbase (docs/runbooks/mcp-gcbinbase-minix.md). The service is Python:
a hash-pinned venv on /usr/bin/python3.12 (the head's python3 is 3.9).

| What | Value |
|---|---|
| Role | `roles/studyinterface_deploy` (site.yml tag `studyinterface_deploy`) |
| Service | `studyinterface-mcp.service`, 127.0.0.1:8085, tree `/opt/studyinterface-mcp` |
| Env | `/etc/studyinterface-mcp/env` (0600); Coreomics token from `vault_studyinterface_submission_api_token` |
| vhost | `roles/nginx/files/conf.d/studyinterface-mcp.conf`, cert HTTP-01 (`roles/certbot`) |
| Access | Cognito lab pool, groups `mcp-studyinterface`, `Administrators` |
| CI deploy | Woodpecker secret `studyinterface_deploy_ssh_key` (push only) -> forced command `deploy <sha>` |

## First-time setup (in order)

1. DNS: `studyinterface.mcp.metabolomics.us` is in `mcp_dns_hosts`; `--tags mcp_dns` (from the
   controller) UPSERTs the A record -> 128.120.143.172, TTL 300, zone metabolomics.us (Z2ANBWTR462YC8).
2. Cognito: group `mcp-studyinterface` (us-west-2_GjtcM0PCp) is in `mcp_cognito_groups`;
   `--tags mcp_cognito_groups` creates it if missing. Add users by hand.
3. Vault: `ansible-vault edit ansible/group_vars/all/vault.yml`, set
   `vault_studyinterface_submission_api_token` (the prod Study Interface ECS task's SUBMISSION_API_TOKEN).
4. Converge from the head: `cd ansible && ansible-playbook site.yml --limit kvm-node-12 --tags studyinterface_deploy`.
   The first run prints the host-generated GitHub deploy key: add it read-only to the repo
   (Settings > Deploy keys).
5. Cert + vhost: `--tags certbot`, then `--tags nginx,mcp_portal`; publish the portal site with
   `--tags mcp_portal_publish`.
6. Woodpecker: `--tags woodpecker_deploy_repos,github_deploy_keys` activates
   metabolomics-us/studyinterface-mcp, creates the secret `studyinterface_deploy_ssh_key` (events: push)
   from `vault_studyinterface_deploy_ci_ssh_key` (the private half of `studyinterface_deploy_ci_pubkey`),
   and registers the head's GitHub deploy key (so step 4's manual registration is only a fallback).
7. Merge to main -> deploy. Verify: `curl https://studyinterface.mcp.metabolomics.us/healthz` 200,
   unauthenticated `POST /mcp` 401, `/.well-known/oauth-protected-resource/mcp` 200, then
   `wcmc-mcp conform https://studyinterface.mcp.metabolomics.us/mcp`.

## Operate

- Logs: `journalctl -u studyinterface-mcp`; deploy logs `/var/log/studyinterface-deploy/`.
- Manual redeploy of a commit on main: `sudo /usr/local/sbin/studyinterface-deploy <sha>`.
- Rollback: `deploy/whiteale/deploy.sh --rollback` from `/var/lib/studyinterface-deploy/repo`.
