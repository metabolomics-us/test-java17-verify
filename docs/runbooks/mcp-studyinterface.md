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

1. DNS by hand (Ansible does not manage Route53): A `studyinterface.mcp.metabolomics.us` ->
   128.120.143.172, TTL 300, zone metabolomics.us (Z2ANBWTR462YC8).
2. Cognito: group `mcp-studyinterface` in us-west-2_GjtcM0PCp; add users.
3. Vault: `ansible-vault edit ansible/group_vars/all/vault.yml`, set
   `vault_studyinterface_submission_api_token` (the prod Study Interface ECS task's SUBMISSION_API_TOKEN).
4. Converge from the head: `cd ansible && ansible-playbook site.yml --limit kvm-node-12 --tags studyinterface_deploy`.
   The first run prints the host-generated GitHub deploy key: add it read-only to the repo
   (Settings > Deploy keys).
5. Cert + vhost: `--tags certbot`, then `--tags nginx,mcp_portal`.
6. Woodpecker: activate metabolomics-us/studyinterface-mcp; add secret `studyinterface_deploy_ssh_key`
   (events: push) holding the private half of `studyinterface_deploy_ci_pubkey`.
7. Merge to main -> deploy. Verify: `curl https://studyinterface.mcp.metabolomics.us/healthz` 200,
   unauthenticated `POST /mcp` 401, `/.well-known/oauth-protected-resource/mcp` 200, then
   `wcmc-mcp conform https://studyinterface.mcp.metabolomics.us/mcp`.

## Operate

- Logs: `journalctl -u studyinterface-mcp`; deploy logs `/var/log/studyinterface-deploy/`.
- Manual redeploy of a commit on main: `sudo /usr/local/sbin/studyinterface-deploy <sha>`.
- Rollback: `deploy/whiteale/deploy.sh --rollback` from `/var/lib/studyinterface-deploy/repo`.
