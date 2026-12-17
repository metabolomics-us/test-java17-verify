# MCP portal Cognito login (mcp.metabolomics.us)

The portal pages (`/`, `*.html`, assets, `/docs/`, `/status.json`) sit behind the lab
Cognito login through `oauth2-proxy-mcp-portal` (127.0.0.1:4183, `roles/mcp_portal`).
`/mcp`, `/.well-known/`, `/healthz`, `/nginx-healthz` and `/metrics` stay ungated;
`scripts/test-mcp-portal.sh` fails if any of them gains an `auth_request`.

## One-time prerequisites (not done by Ansible)

1. Cognito: add the callback URL to the existing client `fleet-dashboards-oauth2proxy`
   (`7ml3dkajbdas7331kg44erdaas`, pool `us-west-2_GjtcM0PCp`). `update-user-pool-client`
   REPLACES the client's settings, so restate all of them:

   ```sh
   aws cognito-idp update-user-pool-client --region us-west-2 \
     --user-pool-id us-west-2_GjtcM0PCp --client-id 7ml3dkajbdas7331kg44erdaas \
     --client-name fleet-dashboards-oauth2proxy \
     --callback-urls https://grafana.metabolomics.us/oauth2/callback \
                     https://status.metabolomics.us/oauth2/callback \
                     https://mcp.metabolomics.us/oauth2/callback \
     --logout-urls https://grafana.metabolomics.us/ https://status.metabolomics.us/ \
                   https://mcp.metabolomics.us/ \
     --allowed-o-auth-flows code --allowed-o-auth-scopes openid email profile \
     --allowed-o-auth-flows-user-pool-client \
     --supported-identity-providers COGNITO \
     --refresh-token-validity 30 --auth-session-validity 3 --enable-token-revocation
   ```

   The client secret is unchanged by this call.
2. Vault: add `vault_mcp_portal_oauth2_cookie_secret` (32 hex chars, e.g. `openssl rand -hex 16`).
   The client secret is the existing `vault_grafana_oidc_client_secret` (same client).

## Apply

```sh
cd ansible
ansible-playbook site.yml --tags mcp_portal,nginx --check --diff
ansible-playbook site.yml --tags mcp_portal,nginx
```

`mcp_portal` runs first (starts the proxy), then `nginx` reloads the vhost.

## Verify

```sh
# Gated pages answer 200 with the sign-in PAGE, not 302: `error_page 401 =
# /oauth2/sign_in` is an internal redirect, so the browser is handed the login
# form directly with no extra hop. Check the body, not just the code.
curl -s https://mcp.metabolomics.us/             | grep -c 'action="/oauth2/start"'  # 1
curl -s https://mcp.metabolomics.us/status.json  | grep -c 'action="/oauth2/start"'  # 1
curl -s -o /dev/null -w '%{http_code}\n' https://mcp.metabolomics.us/healthz      # 200, ungated
curl -s -o /dev/null -w '%{http_code}\n' https://mcp.metabolomics.us/.well-known/oauth-protected-resource  # 200
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://mcp.metabolomics.us/mcp  # 401, ungated

# Sign out must land somewhere else, never on itself.
curl -s -D- -o /dev/null https://mcp.metabolomics.us/oauth2/sign_out | grep -i '^location'  # / , NOT /oauth2/sign_out
```

`X-Auth-Request-Redirect` must not be set on the `/oauth2/` proxy locations:
oauth2-proxy reads it as where to send the browser afterwards, so echoing
`$request_uri` makes `/oauth2/sign_out` redirect to itself and the browser dies
on "too many redirects". `scripts/test-mcp-portal.sh` pins this.

The one deliberate exception is the exact `location = /oauth2/sign_in`: it sets
the header from `$mcp_portal_signin_rd`, a map that carries the requested path
and is empty for every `/oauth2/` path. That returns a signed-out visitor to the
deep link they opened (the access-request mail links to
`/admin/requests/?batch=…`) and cannot loop. Do not remove it and do not add
the header to the `/oauth2/` prefix location.

Restrict to a group: set `mcp_portal_oauth2_allowed_groups: [mcp-read]`.
