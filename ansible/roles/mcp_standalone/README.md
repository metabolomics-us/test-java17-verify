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

Optional access self-service: `MCP_ACCESS_DATABASE_{HOST,PORT,DATABASE,USER,PASSWORD,SSLMODE}`
is the pool of the gateway's `request_access` tool (role `mcp_gateway_access`: reads the
access catalog, inserts pending requests and their mail rows, nothing else). Supply it in
the private environment file only after the go-modules migration that creates the role has
run; without it the tool is not listed and `my_access` points users to the portal. The
password is operator-supplied and never belongs in this repository.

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

### Ops tools (`requeue_samples`, `register_raw`), off by default

`mcp_ops_enabled: false` is the default; `true` adds `MCP_OPS_ENABLED=1` to `write.env`
and needs `mcp_write_enabled` (the tools reuse the writer database role, the queue name
and the region). The AWS identity in the private env file (`AWS_ACCESS_KEY_ID`, the
gateway's default chain) must hold `sqs:SendMessage`/`GetQueueUrl` on the queue and
`s3:ListBucket` + `s3:GetObject` on `data-carrot-raw`; the exact policies are in go-modules
`infra/iam/lcb/README.md`. The gateway probes the writer role's table privileges at start
and, if anything is missing, logs it and publishes no ops tools (it never stops). Use needs
the Cognito group `mcp-lcb-execute`.

`raw_file_presence` (read-only) has no switch: put `MCP_RAW_PRESENCE_AWS_ACCESS_KEY_ID` and
`MCP_RAW_PRESENCE_AWS_SECRET_ACCESS_KEY` (IAM user `mcp-lcb-raw-presence`, `s3:ListBucket` on
`data-carrot-raw` and `data-carrot` only) in the private env file. Without them the tool
answers from registrations and reports both buckets `not_checked`.

### Access self-service (`request_access`), off by default

`mcp_access_enabled: false` is the default. The role then installs
`/etc/mcp-standalone/access.env` with comments only: no `MCP_ACCESS_DATABASE_*` key is
written, because the gateway treats the five `DATABASE_{HOST,PORT,DATABASE,USER,PASSWORD}`
keys as all-or-none and an empty or partial set must never exist. Without them the
gateway just does not offer `request_access`; a broken configuration never stops it.
The unit loads `access.env` after the private env file, like `write.env`.

To enable, set `mcp_access_enabled: true` and `mcp_access_mail_fallback` (required, a bare
address, no default: it receives the request mail when a server has no administrator
owner). Host, port, database name and sslmode default to the write tier's
`mcp_write_database_*` values (same database); the user defaults to `mcp_gateway_access`
(created by the go-modules migration). Optional: `mcp_access_pool_max` (1 to 4, default 2)
and `mcp_access_portal_url` (https; unset = the gateway default
`https://mcp.metabolomics.us`). The secret `MCP_ACCESS_DATABASE_PASSWORD` goes in the
private `mcp_standalone_env_file`, never in the repo; the play fails before changing
anything if a setting is invalid or that key name is absent or empty (names only are
checked). `kvm-node-12` sets both in `host_vars/kvm-node-12.yml`.

The private env file is an operator-maintained file outside this repo (by default
`~/.config/mcp-standalone/env` on the operator machine, passed as
`-e mcp_standalone_env_file=...`; see `docs/runbooks/mcp-lc-binbase.md`, "The env file is
not deployed by the script"). Add the new key to it by hand, as for
`MCP_WRITE_DATABASE_PASSWORD`, then converge.
Tests: `scripts/test-mcp-standalone-access.sh`.
