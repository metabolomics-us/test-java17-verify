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
