# insight-service (https://insight.metabolomics.us)

The LLM job portal from `metabolomics-us/wcmc-data-portal-llm`, on the head node
(whiteale, kvm-node-12). **Public**: every caller authenticates with their own
llm.metabolomics.us gateway key, which the service passes through and validates
against the gateway; jobs are isolated per key; nginx rate limits per client
address. This deployment holds **no secret** of its own (no service key, no vault
variable).

| Piece | Where | Owned by |
|---|---|---|
| vhost `insight.metabolomics.us` | `/etc/nginx/conf.d/insight.conf`, rendered from `roles/nginx/templates/insight.conf.j2` | `nginx` role |
| certificate (Let's Encrypt, DNS-01) | `/etc/letsencrypt/live/insight.metabolomics.us/` | `certbot` role, `certbot_dns_certs` |
| container (compose project `insight`) | `/opt/insight/{docker-compose.yml,config.yaml,.env}`, named volume `insight_insight-data` for `/data` | `insight_deploy` role |
| deploy / rollback tool | `/usr/local/sbin/insight-deploy` | `insight_deploy` role |

Ports: 80 and 443 (nginx, the existing listeners). The container is published on
**127.0.0.1:18580 only**. 18580 because 8080/8090/8091 are taken on the head,
18570-18573 are the inferweave benchmark, and it lies outside the kernel's
ephemeral range (32768-60999). It is `insight_host_port` in both the nginx and
`insight_deploy` role defaults (`scripts/test-insight-service.sh` checks they match).

The container runs as uid/gid 10001 with a read-only root filesystem, `cap_drop:
ALL`, `no-new-privileges`, a tmpfs `/tmp`, and `gateway_url:
https://llm.metabolomics.us`, default model `deepseek_v4-flash-modality-text-quant-mxfp4`
(`insight_default_model`).

## Network gate and rate limit

The vhost is open by default. `insight_allowed_networks` (nginx role defaults,
empty list) renders into an nginx `geo` block; set it to CIDRs to answer **403**
to every other client on :80 and on every :443 location except `/healthz`
(example for UC Davis + private: `127.0.0.1/32, 10.0.0.0/8, 172.16.0.0/12,
192.168.0.0/16, 128.120.0.0/16, 169.237.0.0/16`; not 168.150.0.0/16). A closed gate
denies IPv6 (no UC IPv6 allow-list). `$remote_addr` is the real client address:
nothing sits in front of nginx. `insight_rate_limit` (5r/s) and
`insight_rate_burst` (60) are per client address; one page load makes ~25
requests, so keep the burst above that. Body cap 9m, security headers, 3600 s
timeouts and no buffering (long streams) are in the template. HSTS is not set:
that is the owner's call (see `tls-common.inc`).

## Prerequisites (outside this repo)

1. DNS: `insight.metabolomics.us` A record to **128.120.143.172**.
2. Route53/IAM: the certbot IAM user (`flasheic-certbot`) must be allowed to
   answer the DNS-01 challenge for the new name. The Route53 plugin needs:
   - `route53:ListHostedZones` and `route53:GetChange` on `*`;
   - `route53:ChangeResourceRecordSets` on the `metabolomics.us` hosted zone,
     restricted to the record name `_acme-challenge.insight.metabolomics.us`
     (type TXT), e.g. condition keys `route53:ChangeResourceRecordSetsNormalizedRecordNames`
     = `_acme-challenge.insight.metabolomics.us`, `...RecordTypes` = `TXT`,
     `...Actions` = `UPSERT`, `DELETE` (certbot's plugin uses both; the existing
     policy for the other `_acme-challenge.*` names is the template).
3. A GitHub deploy key (below) on `metabolomics-us/wcmc-data-portal-llm`.
4. An app release that no longer requires `key_file` (the config rendered here
   has none).

## Rollout order: certificate, then vhost, then app

Never apply the vhost before the certificate exists: a conf.d file naming a
missing certificate fails `nginx -t`, every later reload, and the next start of
nginx for all sites. The nginx role refuses to ship conf.d while
`nginx_prereq_certs` (insight.metabolomics.us) has no lineage, and `site.yml` runs
the `certbot` role before `nginx`. Run each step with `--check --diff` first.

```bash
cd ansible
# 1. certificate (issues the lineage as the unprivileged certbot user, DNS-01)
ansible-playbook site.yml --tags certbot --limit kvm-node-12 --check --diff
ansible-playbook site.yml --tags certbot --limit kvm-node-12
sudo -u certbot /usr/local/sbin/certbot-apptainer certificates | grep -A3 insight
# 2. vhost (nginx -t runs in the role before anything reloads)
ansible-playbook site.yml --tags nginx --limit kvm-node-12 --check --diff
ansible-playbook site.yml --tags nginx --limit kvm-node-12
# 3. app: files, wrapper, deploy key
ansible-playbook site.yml --tags insight_deploy --limit kvm-node-12
#    the play prints the public deploy key: add it READ-ONLY on
#    metabolomics-us/wcmc-data-portal-llm (Settings > Deploy keys)
sudo insight-deploy            # builds origin/main, starts it, waits for healthy
```

In `--check` the nginx step only warns that the certificate is missing; in a real
run it refuses. The certbot step fails (and changes nothing else) if the IAM
policy was not extended first.

## Verify

```bash
# on the head: bypasses DNS
curl --resolve insight.metabolomics.us:443:127.0.0.1 https://insight.metabolomics.us/healthz
sudo insight-deploy --status
# redirect on :80
curl -sI http://insight.metabolomics.us/ | head -3
# with insight_allowed_networks set: from an address outside it, / is 403 and /healthz is 200
curl -s -o /dev/null -w '%{http_code}\n' https://insight.metabolomics.us/
```

## Rollback

Images are tagged by commit (`insight-service:<12 hex>`); the previous tag is
kept in `/opt/insight/.env.previous`.

```bash
sudo insight-deploy --rollback        # previous tag, no rebuild (run twice to flip back)
sudo insight-deploy <40-hex sha>      # or redeploy a specific commit on origin/main
```

A release that does not become healthy within 120 s is reverted automatically.
Job state is on the named volume and survives; jobs running at the time are
marked `interrupted`. To take the site down: remove `insight.conf` from
`nginx_templated_vhosts` and converge `--tags nginx`, or
`cd /opt/insight && docker compose down`.
