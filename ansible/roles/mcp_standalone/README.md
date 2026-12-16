# Authenticated MCP standalone service

Whiteale's model mirror owns loopback port 8080. MCP owns **127.0.0.1:8180**,
under the dedicated `mcp-standalone` system account. Nginx keeps the public
`mcp.metabolomics.us` endpoint and streams intact; `/metrics` is available only
on loopback. Prometheus job `mcp` must scrape `127.0.0.1:8180`.

Build the Linux/amd64, CGO-disabled `go-assistant-mcp/cmd/server` binary from a
reviewed go-modules commit with its immutable build stamp. Supply that artifact
and a private mode-0600 environment file to the standalone playbook:

```sh
cd ansible
ansible-playbook playbooks/mcp-standalone.yml \
  -e mcp_standalone_binary_file=/private/path/mcp-standalone \
  -e mcp_standalone_env_file=/private/path/mcp.env
```

The environment must preserve the existing production OAuth issuer/JWKS,
client allowlist, canonical resource URI, allowed origins, and principal
database settings. Never invent a client allowlist or copy unrelated application
credentials. Keep optional read-only query/evidence database and resolver
credentials only when their provenance is verified. Absent optional backends
remain disabled; JSON process health does not assert tool/backend readiness.

The systemd command fixes the listen address even if an old environment file
still specifies 8080. The role refuses to publish the nginx route until JSON
health passes and anonymous MCP access returns 401. The public metrics route
returns 404; authenticated tool access remains enforced by the application.
Binary and nginx changes retain local backups. Nginx is validated before reload.
Re-run with identical inputs to verify idempotency.

Verification: local JSON `/healthz`, loopback Prometheus `/metrics`, public OAuth
metadata, anonymous/invalid-token MCP 401, public metrics 404, and unchanged
mirror response on 8080. No production token is required for negative auth
checks; the source auth/server tests cover successful authenticated requests.


### Directory manifest releases

For a gateway binary with directory validation support, pass
`mcp_standalone_manifest_file` pointing to the same reviewed `manifest.yaml`
release used to build the portal. Set
`MCP_DIRECTORY_MANIFEST=/etc/mcp-standalone/directory.yaml` in the supplied
private environment. Ansible validates the file with the gateway binary
before replacing it, retains a backup, and restarts the gateway when the file
changes. Use the same gateway binary for subsequent manifest-only releases.
Roll back by rerunning the playbook with the previous manifest release.

### Guarded job scheduling (`/mcp-write`), off by default

`mcp_write_enabled: false` is the default. The role then installs
`/etc/mcp-standalone/write.env` containing only `MCP_WRITE_ENABLED=0`; the unit
loads it after the private env file, so a stale line there cannot enable the route.

To enable, set in group/host vars (non-secret): `mcp_write_enabled: true`,
`mcp_write_oauth_client_ids`, `mcp_write_database_{host,name,user}` (and `_port`),
optionally `mcp_write_schedule_queue_name` (default
`StasisScheduleQueue-prod_FARGATE`). Put the secrets in the private
`mcp_standalone_env_file`, never in the repo: `MCP_WRITE_DATABASE_PASSWORD`,
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` (an IAM user limited to
`sqs:SendMessage` and `sqs:GetQueueUrl` on that one queue; whiteale is on-prem, so
there is no instance profile, and the unit has `ProtectHome=true`, so `~/.aws` is not
read). The play fails before changing anything if a setting is empty or a secret key
name is absent or empty (names only are checked, values are never printed).
Access still needs the Cognito group `mcp-lcb-execute` (created with
`--tags mcp_cognito_groups`) and a database grant. The Cognito resource server
scope `mcp/write` and the app-client allowed scopes are NOT managed here.
Tests: `scripts/test-mcp-standalone-write.sh`.
