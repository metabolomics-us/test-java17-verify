# gcbinbase and minix MCP servers (whiteale)

Two read-only MCP servers, same shape as masswiki (`roles/masswiki_deploy`):

| | gcbinbase | minix |
|---|---|---|
| URL | `https://gcbinbase.mcp.metabolomics.us/mcp` | `https://minix.mcp.metabolomics.us/mcp` |
| repo | `metabolomics-us/gcbinbase-mcp` | `metabolomics-us/minix-mcp` |
| loopback port | 8083 | 8084 |
| service / dir / env | `gcbinbase-mcp`, `/opt/gcbinbase-mcp`, `/etc/gcbinbase-mcp/env` | `minix-mcp`, `/opt/minix-mcp`, `/etc/minix-mcp/env` |
| role | `gcbinbase_deploy` | `minix_deploy` |
| DB | `binbase` on venus, user `mcp_ro` | `minix` on venus, user `mcp_ro` |
| allowed groups | `mcp-gcbinbase`, `Administrators` | `mcp-minix`, `Administrators` |
| vault | `vault_gcbinbase_db_password` | `vault_minix_db_password` |

8082 is taken on whiteale (docker0 vhost, see `host_vars/kvm-node-12.yml`); 8083, 8084 and 15432 appear nowhere else in the repo.

## Shape

```
client --443--> nginx (conf.d/<id>-mcp.conf) --> 127.0.0.1:<port>  node dist/index.js (systemd <id>-mcp)
                                                        |
                                    direct:  venus.fiehnlab.ucdavis.edu:5432      (cleartext, campus LAN)
                                    tunnel:  127.0.0.1:15432 --autossh--> venus 127.0.0.1:5432
```

CI deploys on a push to `main`: a Woodpecker step runs `ssh <id>-deploy@whiteale "deploy <sha>"` with a forced-command key; the head re-checks the SHA against GitHub and runs the repo's `deploy/whiteale/deploy.sh` (`--build`, `--install`, `--verify`, `--rollback`, identical contract to masswiki-mcp). **Each new repo must ship that script (copy and adapt masswiki-mcp's) and a `.woodpecker/deploy.yaml` like masswiki-mcp's**, otherwise the first deploy fails.

## Database access: direct or tunnel

venus runs PostgreSQL 9.1 whose TLS is broken, so both servers use `sslmode=disable`.

* **Direct (default, `venus_pg_tunnel_enabled: false`)**: DB traffic, including the `mcp_ro` password exchange, is cleartext on the campus LAN. venus needs a `pg_hba.conf` line allowing `mcp_ro` from whiteale (128.120.143.172) to `binbase` and `minix`.
* **Tunnel (`venus_pg_tunnel_enabled: true`, `roles/venus_pg_tunnel`)**: autossh forwards `127.0.0.1:15432` to venus's own `127.0.0.1:5432`; traffic is encrypted and pg_hba only needs a loopback rule. Costs: a dedicated ssh account on venus (`venus-tunnel`, port forwarding only), its private key in the vault (`vault_venus_tunnel_ssh_key`), and one more thing that can be down.

To switch: set `venus_pg_tunnel_enabled: true` in `ansible/group_vars/all/main.yml`, fill `venus_pg_tunnel_known_hosts` (below), add the vault key, converge `--tags venus_pg_tunnel,gcbinbase_deploy,minix_deploy`. The deploy roles then render `*_DB_HOST=127.0.0.1`, `*_DB_PORT=15432` and restart the services.

Host key: the role pins venus's ECDSA key (fingerprint `SHA256:7/zZzLTv0Iq5cWpmPl9C0w7tuKREq6xzD5v1AKQZB5o`) and verifies it against `venus_pg_tunnel_known_hosts`, which is **empty until someone fills it**:

```
ssh-keyscan -t ecdsa venus.fiehnlab.ucdavis.edu | tee /dev/stderr | ssh-keygen -lf -   # fingerprint must match
```

Put that known_hosts line into `roles/venus_pg_tunnel/defaults/main.yml`. On venus create the account with a key restricted to forwarding, e.g. in `~venus-tunnel/.ssh/authorized_keys`: `restrict,port-forwarding,permitopen="127.0.0.1:5432" ssh-ed25519 AAAA...`.

## Deploy order

1. **DNS**: list the names in `mcp_dns_hosts` (`ansible/group_vars/all/main.yml`) and run `ansible-playbook site.yml --limit kvm-node-12 --tags mcp_dns` from the controller (its aws CLI credentials). It UPSERTs A records -> `mcp_dns_target_ip` (128.120.143.172) in `metabolomics.us` (`Z2ANBWTR462YC8`), TTL 300, and never deletes. Add `--check` first to see what would change.
2. **venus**: create `mcp_ro` (read-only, `statement_timeout` is also set by the app) on `binbase` and `minix`; pg_hba as above. Choose direct or tunnel.
3. **Vault** (`ansible-vault edit ansible/group_vars/all/vault.yml`): `vault_gcbinbase_db_password`, `vault_minix_db_password` (and `vault_venus_tunnel_ssh_key` for the tunnel). Names are in `vault.yml.example`.
4. **CI keypair per repo**: `ssh-keygen -t ed25519 -N '' -C 'woodpecker <id>-mcp deploy (push to main only)' -f ./<id>_deploy`. Private half -> the vault as `vault_<id>_deploy_ci_ssh_key` (the Woodpecker secret is created from it in step 6). Public half (one line) -> `gcbinbase_deploy_ci_pubkey` / `minix_deploy_ci_pubkey` in the role defaults. Delete the local private file.
5. **Converge** (from the head, never from CI): 
   `cd ansible && ansible-playbook site.yml --limit kvm-node-12 --tags gcbinbase_deploy,minix_deploy,venus_pg_tunnel` (creates accounts, generates the deploy keys, writes units and env, starts the services; they fail until step 7 has installed code).
6. **Woodpecker and GitHub**: with the repo in `woodpecker_deploy_repos_list` (roles/woodpecker_deploy_repos/defaults), `--tags woodpecker_deploy_repos,github_deploy_keys` activates the repo in Woodpecker, creates the secret `<id>_deploy_ssh_key` (events: push) from the vault, and registers the head-generated key (`/var/lib/<id>-deploy/github_ed25519.pub`) as a **read-only** deploy key on `metabolomics-us/<id>-mcp`.
7. **Certificates**: `ansible-playbook site.yml --limit kvm-node-12 --tags certbot` issues both lineages by HTTP-01 through the shared webroot (no IAM change needed; the A records from step 1 must resolve). `nginx_prereq_certs` makes the nginx role refuse to ship the vhosts until the certs exist.
8. **nginx and portal**: `--tags nginx,mcp_portal`. The portal now probes both servers and, with `mcp_portal_oauth2_allowed_groups: []`, any user of the lab Cognito pool can sign in. To publish the portal site itself (built from wcmc-mcp on the controller), add `--tags mcp_portal_publish`.
9. **Cognito**: the groups `mcp-gcbinbase` and `mcp-minix` are in `mcp_cognito_groups`; `--tags mcp_cognito_groups` creates missing groups (never deletes, never changes membership). Add users by hand; without a group only `Administrators` can call the tools.
10. **First deploy**: merge to `main` in each `*-mcp` repo (or re-run its Woodpecker pipeline).

## Verify

```
curl -s https://gcbinbase.mcp.metabolomics.us/healthz                                   # 200 {"status":"ok",...}
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://gcbinbase.mcp.metabolomics.us/mcp  # 401 without a token
curl -s https://gcbinbase.mcp.metabolomics.us/.well-known/oauth-protected-resource      # 200, advertises the Cognito issuer
# same for minix.mcp.metabolomics.us
ssh kvm-node-12 'systemctl is-active gcbinbase-mcp minix-mcp venus-pg-tunnel; ss -ltn | grep -E ":(8083|8084|15432) "'
```

A `/healthz` of `degraded` or a DB error in `journalctl -u gcbinbase-mcp` usually means an empty password in `/etc/<id>-mcp/env` (vault entry missing at converge; the role prints a warning) or pg_hba.
