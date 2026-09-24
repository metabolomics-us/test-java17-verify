# certbot role

Renews the head's Let's Encrypt certificates with certbot running from an
Apptainer image as the unprivileged system user `certbot`. **Root never runs
certbot on this host.**

```
certbot-apptainer.timer (twice daily, randomized)
  -> certbot-apptainer.service     User=certbot, hardened, no capabilities
       -> /usr/local/sbin/certbot-apptainer     refuses uid 0
            -> apptainer exec --containall  certbot-dns-route53-<tag>-<digest>.sif
                 certbot renew ...
                   deploy hook: touch /var/lib/certbot/reload/nginx.stamp
certbot-nginx-reload.path (root)  watches the stamp
  -> certbot-nginx-reload.service  nginx -t && systemctl reload nginx
```

## What it manages

| Path | Owner | Why |
|---|---|---|
| `/var/lib/certbot/images/*.sif` | certbot | `docker.io/certbot/dns-route53`, pinned by index digest in `defaults/main.yml`; pulled by certbot, never root |
| `/etc/letsencrypt` (whole tree) | certbot | config dir. Same path as before, so no vhost changes. Keys stay 0600 under 0700 dirs; nginx's master (root) still reads them |
| `/var/lib/letsencrypt/.well-known/acme-challenge` | certbot | the webroot every webroot lineage and every vhost uses. The webroot's top stays root |
| `/var/lib/certbot/work` | certbot | certbot `--work-dir` |
| `/var/log/certbot` | certbot | certbot `--logs-dir`, rotated by `/etc/logrotate.d/certbot-apptainer` (`su certbot certbot`) |
| `/var/lib/certbot/.aws/{credentials,config}` | certbot, 0600 | Route53 key for the dns-route53 lineages, from the vault |
| `/usr/local/sbin/certbot-apptainer` | root | the one way to run certbot here |
| `certbot-renew.{timer,service}` (RPM) | — | **masked** |

The Route53 key (IAM user `flasheic-certbot`, TXT changes on
`_acme-challenge.{flasheic,flasheic-onprem,mcp}.metabolomics.us` only) is
bound read-only into the container and named by path
(`AWS_SHARED_CREDENTIALS_FILE`), so it never appears in argv, the environment
of a unit, or a process listing. Vault vars:
`vault_certbot_aws_access_key_id`, `vault_certbot_aws_secret_access_key`;
`scripts/vault-recover.py` reads them back from the credentials file.

## Why the log and work dirs moved

`/etc/letsencrypt`, `/var/lib/letsencrypt` and `/var/log/letsencrypt` belong
to the `certbot` RPM. The work and log dirs moved to paths no package owns;
`/var/lib/letsencrypt` is also the ACME webroot nginx serves, so it is not a
work dir either. The top of `/etc/letsencrypt` cannot move (nginx reads it)
and is the one path an RPM upgrade could reset to root. If that ever happens,
the timer's run fails with a permission error on `.certbot.lock`; re-converge
this role (or remove the RPMs, which nothing uses any more).

## Hardening

Probed on whiteale against apptainer 1.5 in its unprivileged (user-namespace)
mode: `NoNewPrivileges`, empty `CapabilityBoundingSet`, `ProtectSystem=strict`
with explicit `ReadWritePaths`, `ProtectHome`, `PrivateTmp`, the
`Protect*` kernel/clock/hostname/proc set, `RestrictSUIDSGID`,
`RestrictAddressFamilies`. **Not** `PrivateDevices` (hides `/dev/fuse`, and
squashfuse cannot mount the SIF), nor `RestrictNamespaces`/`PrivateUsers`/
`SystemCallFilter` (apptainer is a namespace tool).

## Operating it

```bash
# rehearse every lineage against the staging server (no real renewal)
systemctl start certbot-apptainer-dryrun.service; journalctl -u certbot-apptainer-dryrun -n 50

# ask certbot anything, as certbot
sudo -u certbot /usr/local/sbin/certbot-apptainer certificates

# a real renewal now (normally the timer's job)
systemctl start certbot-apptainer.service

# converge only this role
cd ansible && ansible-playbook playbooks/certbot.yml --check --diff
```

Bumping the image: change `certbot_image_tag` and `certbot_image_digest`.
The role pulls a new SIF beside the old one and repoints the wrapper; old
SIFs are left in `/var/lib/certbot/images/` to delete by hand.

A new certificate is issued the same way, e.g.
`sudo -u certbot /usr/local/sbin/certbot-apptainer certonly --webroot -w /var/lib/letsencrypt -d NAME`
(webroot) or `... certonly --dns-route53 -d NAME` (the IAM policy must allow
that name's `_acme-challenge` record first).
