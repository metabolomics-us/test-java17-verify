# mcp_portal

Serves the MCP portal at `https://mcp.metabolomics.us/` (spec
`docs/specs/2026-11-30-wcmc-mcp-go-live.md` section 3.4). Two parts:

1. **nginx** (`roles/nginx/files/conf.d/mcp.conf`): `/mcp`, `/.well-known/`,
   `/healthz` (and `/metrics`, still 404) are unchanged and go to `mcp_backend`.
   Everything else is static files from `/srv/mcp-portal`, 404 when absent.
2. **This role**: the docroot, and a systemd timer (60 s) that probes every
   server's health endpoint and rewrites `/srv/mcp-portal/status.json`
   atomically. The probe list is `mcp_portal_probes` in `defaults/main.yml`.

## Converge

```sh
cd ansible
ansible-playbook site.yml --tags mcp_portal --check --diff   # review
ansible-playbook site.yml --tags mcp_portal,nginx            # docroot + timer, then the vhost
```

`mcp_portal` must run before `nginx`; `site.yml` orders them, and with the two
tags together nothing is out of order.

## Deploy the site

The portal files come from `metabolomics-us/wcmc-mcp` (`npm ci && npm run build`
produces `site/dist`). The `mcp_portal_publish` tag does it from the controller:
it checks out `mcp_portal_publish_ref` (default `main`; pin a commit or tag for a
release) into `ansible/.ansible/mcp-portal-publish` (gitignored), builds, and
rsyncs to `/srv/mcp-portal` with `--delete --exclude status.json`, so
`status.json` is never touched. It is **not** part of `--tags mcp_portal`; only an
explicit tag runs it.

```sh
cd ansible
ansible-playbook site.yml -l kvm-node-12 --tags mcp_portal_publish --check --diff   # build + rsync --dry-run
ansible-playbook site.yml -l kvm-node-12 --tags mcp_portal_publish                  # publish
ansible-playbook site.yml -l kvm-node-12 --tags mcp_portal_publish -e mcp_portal_publish_ref=<sha>
```

The controller needs `git`, `node`/`npm` and a GNU rsync: macOS `/usr/bin/rsync`
is openrsync and rejects `--chmod=D0755,F0644`, so the role picks
`/opt/homebrew/bin/rsync` (`brew install rsync`) or `mcp_portal_publish_rsync`.
Content is compared by checksum; lines that differ only by timestamp are not
reported as changes.

## Cognito groups and Route53 records (controller-side, opt-in)

Both use the workstation's own AWS credentials (not the certbot IAM user, which
can only write `_acme-challenge` TXT records), create or upsert only, and never
delete or change group membership. The lists live in `group_vars/all/main.yml`
(`mcp_cognito_groups`, `mcp_dns_hosts`); `scripts/test-mcp-platform.sh` fails when
a deploy role or certbot lineage names something that is not listed.

```sh
ansible-playbook site.yml -l kvm-node-12 --tags mcp_cognito_groups,mcp_dns --check   # report only
ansible-playbook site.yml -l kvm-node-12 --tags mcp_cognito_groups,mcp_dns           # create / upsert
```

Adding an MCP server: add its `mcp-<id>` group and `<id>.mcp.metabolomics.us`
host to those lists, run the two tags, then the deploy.

## Check

```sh
systemctl list-timers mcp-portal-status.timer
# status.json is gated with the portal, so from off-box it answers with the
# sign-in page, not JSON. Read it on the host instead.
sudo -n cat /srv/mcp-portal/status.json
curl -s https://mcp.metabolomics.us/healthz        # still the backend's, ungated
curl -s -o /dev/null -w '%{http_code}\n' https://mcp.metabolomics.us/   # portal, 200
```

Tests: `scripts/test-mcp-portal.sh`.

## MCP administration proxy

The administration proxy is disabled by default. After the Cognito-authorized
`go-settings` routes have been deployed to dev, set
`mcp_portal_admin_api_host=dev-api.metabolomics.us` on the corresponding
portal deployment. The API stage must set `MCP_ACCESS_CLIENT_ID` to the
OAuth client used by that portal and `MCP_ACCESS_GROUPS` to the approved
catalog groups. Empty configuration leaves membership changes disabled.

Job-schedule policy routes (same Origin and `X-MCP-CSRF` checks on POST, 8k body limit):
`GET|POST /admin/api/job-schedule` and `POST /admin/api/job-schedule/preview`, forwarded
to go-settings `/settings/mcp-access/job-schedule[/preview]`.

Email-group access routes (the portal's Groups page): `GET /admin/api/email-access`,
`POST /admin/api/email-access/changes` (64k body limit) and
`POST /admin/api/email-access/resolve`, forwarded to go-settings
`/settings/mcp-access/email-access[/changes|/resolve]`. POSTs need the same Origin and
`X-MCP-CSRF` checks. Without these routes the page reports the service as unavailable.

The proxy forwards the access token from its internal oauth2-proxy subrequest.
The POST routes require the portal Origin and the `X-MCP-CSRF` header.
The API still checks the user's identity and administrator permissions
against the current directory projection.

## Publish from Woodpecker

The optional receiver accepts a static artifact produced by the checked
`wcmc-mcp` main-branch build. It needs no GitHub credential on the web host.
It accepts only the SSH command `publish`. The receiver runs as the portal
file owner and validates the complete artifact before syncing it. It preserves
the live `status.json` and records the last successful pipeline in
`/var/lib/mcp-portal-publish/release.json`.

Set `mcp_portal_publish_ci_public_key` to the dedicated deployment key's
`ssh-ed25519 <public-key>` value without a comment. Limit its private half
to push events in the `mcp_portal_publish_ssh_key` Woodpecker secret on
`metabolomics-us/wcmc-mcp`. Converge the receiver before merging the portal
publication step.

```sh
ansible-playbook site.yml -l kvm-node-12 --tags mcp_portal_ci_publish --check
ansible-playbook site.yml -l kvm-node-12 --tags mcp_portal_ci_publish
```

To pause CI publication for a manual rollback, remove the dedicated CI secret
or revoke the configured SSH key before using the manual publish procedure.
