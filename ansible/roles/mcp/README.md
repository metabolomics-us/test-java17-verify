# mcp role

Deploys the central MCP server as a Slurm job in an Apptainer container. See
`docs/runbooks/mcp-slurm-deploy.md` for the design, rollout, rollback and cutover.

- Minimum ansible-core: **2.14**.
- Off unless `mcp_job_enabled: true`.
- Entry points: `playbooks/mcp.yml` (converge + node firewall), `playbooks/mcp-rollout.yml`,
  `playbooks/mcp-rollback.yml`.

## Secrets file format (`mcp_env_file`)

Read literally inside the container, never evaluated by a shell:

- one `KEY=VALUE` per line; `KEY` is `[A-Za-z_][A-Za-z0-9_]*`;
- no quoting: the value is everything after the first `=` (quotes, `$`, spaces included);
- blank lines and lines starting with `#` are ignored;
- empty values and CRLF line endings are rejected (the job exits 78);
- `PATH`, `LD_PRELOAD`, `LD_LIBRARY_PATH`, `BASH_ENV`, `ENV` and `IFS` may not be set (exit 78);
- every name in `mcp_required_env_keys` must be present with a value.

Two database credential sets are required, by design for this deployment: the
principal database (`LCB_DATABASE_HOST/PORT/DATABASE/USER/PASSWORD`, read by
`db.ConnectEnv()`; the server does not start without it) and the separate
`MCP_READER_DATABASE_*` set for the least-privilege `mcp_reader` role behind
the `sql_select` tier. The reader keys stay required even while `sql_select` is
switched off, so a deployment never starts half-configured.

## Guarded job scheduling (`/mcp-write`)

`mcp_write_enabled: false` by default. When true, `mcp_write_required_env_keys` (`MCP_WRITE_*`, `SCHEDULE_QUEUE_NAME`, `AWS_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`) are added to the names the converge check and the job require in `mcp_env_file`, and `MCP_WRITE_ENABLED=1` must be set there. See `roles/mcp_standalone/README.md`.
