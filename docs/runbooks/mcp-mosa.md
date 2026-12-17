# mosa-mcp on the head (mosa.mcp.metabolomics.us)

MCP server for the Mosa (peak3d) peak picker (repo metabolomics-us/mosa-mcp, private): single-sample
picks, raw-data upload over HTTP, study runs as Slurm jobs. Same deploy pattern as slurm-mcp
(docs/runbooks/mcp-slurm.md) with two differences: the release lives on BeeGFS, not in `/opt`, and
there is no website, oauth2-proxy or KMS. The MCP endpoint `/mcp` validates bearer tokens itself
(Cognito, gateway federation, Auth0 on `mosa.auth.mcp.metabolomics.us`).

| What | Value |
|---|---|
| Role | `roles/mosa_mcp_deploy` (site.yml tag `mosa_mcp_deploy`) |
| Service | `mosa-mcp.service` as user `mosa-mcp` (uid/gid 1100), 127.0.0.1:8095 (`mosa_mcp_port`) |
| Releases | `/mnt/beegfs/opt/mosa/releases/<commit>/venv`, `current` -> release (`mosa_mcp_root`) |
| State | `.../data` (pick cache, uploads, run DB), `.../libraries`, per cluster `shared_dir` and `scratch_dir` |
| Config | `/etc/mosa-mcp/env` (no secrets), `/etc/mosa-mcp/clusters/<id>.yaml` (from `mosa_mcp_clusters`), `/mnt/beegfs/opt/mosa/etc/aws-credentials` (0400 mosa-mcp; the jobs read it too) |
| vhosts | `roles/nginx/files/conf.d/mosa-mcp.conf` (+ `/upload/`, PUT only, 4 GB streamed), `mosa-auth-mcp.conf` |
| Access | Cognito groups `mcp-mosa` (read), `mcp-mosa-write` (upload), `mcp-mosa-execute` (runs), `Administrators` |
| CI deploy | Woodpecker secret `mosa_mcp_deploy_ssh_key` (push only) -> forced command `deploy <sha>` |

## Admin configuration

Everything an admin may change is a variable of the role: `mosa_mcp_root`, `mosa_mcp_data_dir`,
`mosa_mcp_library_dir`, `mosa_mcp_clusters` (a list: one entry per cluster, each with its own
`shared_dir`, `scratch_dir`, `python`, `partition`, limits), `mosa_mcp_env`. To add a cluster, append
an entry to `mosa_mcp_clusters` and converge; exactly one enabled cluster is `default: true`. Only
`access: local` exists in the server: the new cluster's `shared_dir` must be mounted at that path on
the head, and the `mosa-mcp` uid must exist there.

## First-time setup (in this order)

1. Cognito: groups `mcp-mosa`, `mcp-mosa-write`, `mcp-mosa-execute` (`--tags mcp_cognito_groups`).
2. Vault: `vault_mosa_mcp_aws_access_key_id`, `vault_mosa_mcp_aws_secret_access_key` (read-only S3 key
   for `data-carrot`); optionally `vault_mosa_mcp_deploy_ci_ssh_key`.
3. DNS: `--tags mcp_dns` (`mosa.mcp` and `mosa.auth.mcp` are in `mcp_dns_hosts`).
4. Account on the head and every node: `--tags users` (cluster_users entry `mosa-mcp`, uid 1100; the
   Warewulf `users` overlay reaches the nodes within about 60 s). Python 3.11 on head and nodes.
5. CI key: generate an ed25519 pair, put the private half into the Woodpecker secret
   `mosa_mcp_deploy_ssh_key` (or `--tags woodpecker_deploy_repos` with the vault copy), set
   `mosa_mcp_deploy_ssh_pubkey` to the public half.
6. Converge on the head: `--tags mosa_mcp_deploy`, then `--tags woodpecker_deploy_repos,github_deploy_keys`
   (registers the head's read-only deploy key on the repo), `--tags certbot`, `--tags nginx`.
7. Merge to main of mosa-mcp -> deploy. Verify: `/healthz` 200, unauthenticated `POST /mcp` 401,
   `PUT /upload/x` with a bad token is refused by the app (4xx), `GET /upload/x` is refused by nginx (403).

## Operations

- Logs: `journalctl -u mosa-mcp`; deploy logs `/var/log/mosa-mcp-deploy/`.
- Manual redeploy of a commit on main: `sudo /usr/local/sbin/mosa-mcp-deploy <sha>`.
- No Slurm accounting association is needed for the account (slurm.conf has no
  `AccountingStorageEnforce`); a cluster profile may set `account:` / `sbatch_args` if one ever is.
