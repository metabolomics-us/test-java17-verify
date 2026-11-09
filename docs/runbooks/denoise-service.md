# denoise.metabolomics.us (impossible-mass denoise service)

The REST API and web page of `metabolomics-us/impossible-mass-denoise`, open to anyone (no login).
BinView calls it to colour possible and impossible ions. Design:
`impossible-mass-denoise/docs/superpowers/specs/2026-10-30-denoise-service-auto-deploy-design.md`.

## Shape

```
push to main --> Woodpecker (gate, service-gate, deploy) --ssh forced command--> denoise-deploy@kvm-node-12
                                                                                   |  re-derives tip of origin/main from GitHub
                                                                                   |  builds release as denoise-deploy (hash-pinned lock)
                                                                                   v
  browser/BinView --> nginx :443 (head) --hash $remote_addr--> kvm-node-7:8300, kvm-node-8:8300   (BeeGFS /mnt/beegfs/opt/denoise/{releases,current,etc})
```

| Piece | Where |
|---|---|
| DNS | Route53 zone `metabolomics.us.` (Z2ANBWTR462YC8): `denoise A 128.120.143.172 TTL 300` (created 2026-10-30, same IP as ci/review/grafana/flasheic) |
| TLS | Let's Encrypt via the `certbot` role (Route53 DNS-01, unprivileged). The ACM wildcard `*.metabolomics.us` cannot be used: public ACM certificates are not exportable, so nginx cannot load them |
| IAM | Inline policy `flasheic-certbot-route53` on user `flasheic-certbot`, now including `_acme-challenge.denoise.metabolomics.us` (TXT only). The tracked copy is `deploy/whiteale/aws/flasheic-certbot-route53.json` in `metabolomics-us/flasheic` (PR #145) |
| nginx | `ansible/roles/nginx/files/conf.d/denoise.conf` (upstream `denoise_backend`, hashed on the client address so the per-process rate limits stay per client) |
| Deploy trigger | role `denoise_deploy` (forced-command account, role-owned deploy script, sudoers drop-in) |
| Nodes | role `denoise_nodes` (Warewulf overlay `denoise-service`, node host keys, DRAIN); same drained pair as FlashEIC |
| Release layout | `/mnt/beegfs/opt/denoise/releases/<sha>/{app,venv}`, symlink `current`, `etc/config.yaml` (YAML only) |
| Logs | head: `/var/log/denoise-deploy/<time>-<sha>.log`; nodes: `journalctl -u denoise-service` |

Unlike `flasheic_deploy`, the privileged script lives in this role. Nothing from the repo runs as root:
the repo supplies only `requirements-service.lock` (installed with `--require-hashes --only-binary=:all:` by the
unprivileged `denoise-deploy` user) and `ops/deploy/smoke.json` (parsed as data by the role's probe).
Trust boundaries: `/var/lib/denoise-deploy`, `/mnt/beegfs/opt/denoise`, `current` and `etc/config.yaml` are
root-owned; the deploy user owns only `repo/`, its GitHub key and `releases/`. The probe lives in
`/usr/local/libexec`, runs as `nobody` with `python3 -I`, refuses redirects and never prints the service's
answers. Residual: a compromised deploy user could alter a built release's files (it serves only as an
unprivileged DynamicUser) but cannot repoint `current` or change what root executes.

## First-time setup (operator-owned, in order)

1. **Merge** the cluster PR and the `impossible-mass-denoise` deploy PR.
2. **Certificate first** (nginx's `nginx -t` fails while the vhost's certificate file does not exist):
   `ansible-playbook site.yml --tags certbot`, confirm `/etc/letsencrypt/live/denoise.metabolomics.us/`.
3. `ansible-playbook site.yml --tags denoise_deploy,denoise_nodes,nginx`. The run prints the head's read-only
   GitHub deploy key.
4. **GitHub** (repo admin): add that public key as a read-only deploy key on `metabolomics-us/impossible-mass-denoise`.
5. **Woodpecker**: add the secret `denoise_deploy_ssh_key` (events: push only) to repo `impossible-mass-denoise`
   (id 40) with the private half of the key whose public half is `denoise_deploy_ci_pubkey` in
   `roles/denoise_deploy/defaults/main.yml`. Rotating means replacing both halves.
6. **Nodes**: the overlay reaches a node only at boot. Reboot `kvm-node-7` and `kvm-node-8` one at a time
   (`scontrol reboot nextstate=DOWN reason="denoise overlay" kvm-node-7`), then re-drain
   (`scontrol update NodeName=kvm-node-7 State=DRAIN Reason="denoise service host"`). FlashEIC runs on the same
   nodes: do one node at a time. Without a reboot, the unit can be tested by hand with
   `scp` of the unit to `/etc/systemd/system/` and `systemctl enable --now`, which a reboot then replaces.
7. **First release**: either re-run the latest `main` pipeline (its `deploy` step) or on the head
   `sudo /usr/local/sbin/denoise-deploy <tip sha>`.
8. **Verify**: `curl -s https://denoise.metabolomics.us/healthz` shows fingerprint `5aae4ec26694da4d`;
   open the page; run the classify example.

CI runs on hive, not on the fabric: the deploy step connects to whiteale's PUBLIC address (128.120.143.172:22),
pinned to its current ssh ed25519 host key, and the key's `from=` list is `192.168.5.0/24,169.237.233.0/24`
(hive's observed source, 2026-10-30). If a deploy is refused with "not from a permitted host", the head's
`journalctl _COMM=sshd-session` shows the source address; widen `denoise_deploy_from` only on that evidence.
If the host is ever rebuilt, re-pin its key in `ops/ci/woodpecker-deploy.sh` (a stale pin fails before authentication).

## Normal operation

- Every push to `main` that passes the gates deploys by itself: build, roll node-7 then node-8 with a readiness
  gate (`/healthz` 200 with the expected fingerprint and both tables loaded, plus a smoke classification), and
  restore the previous release on any failure (exit non-zero, so the pipeline goes red).
- A commit that is no longer the tip of `main` reports "superseded" and exits 0; the newer commit deploys itself.
- A chemistry change bumps the fingerprint in `ops/deploy/smoke.json` in the same commit.
- Old releases are never deleted automatically. Prune by hand: keep `current`, its predecessor and a few more.

## Rollback

```bash
# on the head, as root: pick an older release that still has .ready
ln -sfn /mnt/beegfs/opt/denoise/releases/<sha> /mnt/beegfs/opt/denoise/current.new && mv -T /mnt/beegfs/opt/denoise/current.new /mnt/beegfs/opt/denoise/current
for n in kvm-node-7 kvm-node-8; do ssh root@$n systemctl restart denoise-service; done
```

The next push to `main` rolls forward again; revert the commit in git to keep the old release.

## Traps

- **Cert before nginx**: see step 2. A converge of `--tags nginx` before the certificate exists stops at `nginx -t`.
- **Rate limits are per process.** nginx hashes on `$remote_addr`; never switch the upstream to round-robin.
- **X-Forwarded-For is overwritten**, not appended, so clients cannot pick their own rate-limit identity. Any
  host on the fabric that can reach `:8300` can still send its own header (same trust as FlashEIC). Optional
  hardening: allow `:8300` only from `192.168.5.31` in the nodes' firewall.
- The shared config binds `0.0.0.0` (one file for both nodes).
- `DynamicUser` needs the release tree world-readable; the role creates it with umask 022.

## nginx conf.d adoption (2026-10-30)

whiteale's live `conf.d` had drifted from the `nginx` role: five vhosts were live-only (`s3`, `artifacts`,
`peakaboo`, `inferweave-benchmark` with its `bench-intake-zones` / `bench-auth-zones`) and `mcp.conf` /
`viking.conf` had been edited on the host. With purge on, a converge would have DELETED the live-only files
and taken those sites offline, so the live copies were adopted verbatim into `roles/nginx/files/conf.d/`
(repo == live; a converge is a no-op for them). Sources of truth: peakaboo's file is also tracked in
`metabolomics-us/peakaboo` (`deploy/whiteale/nginx/`); s3/artifacts belong to the INFRA-001 Artifact Studio
work; the bench files belong to the InferWeave bench deploy. `mcp.conf` carries the live fix (upstream
127.0.0.1:8180 and `location = /metrics { return 404; }`). `viking.conf` is the live single-upstream version
(OpenViking :8090); the earlier repo fragment routing `/` to the viking-portal (:8091) was NOT adopted, so
decide whether the portal should front the site before changing it. The leftover backup
`mcp.conf.3321340.2026-10-22@15:33:30~` on the host is inert and was left in place.

### flasheic-mcp.conf (2026-11-09)

`flasheic-mcp.conf` went live on whiteale for `flasheic.mcp.metabolomics.us` (TLS terminus, 60 r/m per client,
proxy to the `flasheic-mcp` container on `127.0.0.1:8181`). It was written on the host by that service's own
deploy step, so it was live-only: with purge on, a `--tags nginx` converge would have deleted it and taken the
public MCP endpoint offline. Captured verbatim, `sha256 dc85131cf1f735f68bae68d53b2f788a272212726b0f1de83aa51692c6e1d808`,
matching the host byte for byte; repo == live again, so a converge is a no-op. It includes the shipped
`conf.d/tls-common.inc` and needs no vault secret.

Its certificate is the `certbot` role's business, not a gap: the lineage renews with `authenticator = webroot`
against `/var/lib/letsencrypt`, which this vhost serves at `/.well-known/acme-challenge/` on `:80`, the renewal
deploy hook touches `/var/lib/certbot/reload/nginx.stamp`, and the root `certbot-nginx-reload.path` unit answers
that stamp with `nginx -t` then a reload. Rehearsal on 2026-11-09
(`sudo -u certbot /usr/local/sbin/certbot-apptainer renew --cert-name flasheic.mcp.metabolomics.us --dry-run`)
reported all simulated renewals succeeded. What WAS missing was inventory -- the lineage appeared in neither
`certbot_dns_certs` nor `certbot_webroot_lineages`, so no converge ever looked at it. It is listed in
`certbot_webroot_lineages` now; keep it out of `certbot_dns_certs`, because the Route53 key is scoped to
`_acme-challenge.{flasheic,flasheic-onprem,mcp,ci,denoise}` and cannot answer for this name. Check with
`ssh whiteale 'cd /etc/nginx/conf.d && sha256sum *.conf *.inc | sort -k2'` against
`sha256sum ansible/roles/nginx/files/conf.d/* | sort -k2`, and keep the two lists the same set before turning
purge on against a new host.
