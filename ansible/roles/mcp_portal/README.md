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
produces `site/dist`). Copy them to the host; never delete `status.json` and do
not preserve owner/permissions (the docroot is owned by the status writer):

```sh
rsync -rlt --delete --exclude status.json --chmod=D0755,F0644 site/dist/ whiteale:/srv/mcp-portal/
```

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
