# MCP "access required" self-service page: one switch

Four MCP servers on whiteale and the LC-BinBase gateway can point their "access required" message at
the self-service page `https://mcp.metabolomics.us/access/` instead of saying "ask the lab
administrator". The settings exist in every server and are **OFF by default**. This repo switches
them with two variables in `ansible/group_vars/all/main.yml`:

| variable | default | effect |
|---|---|---|
| `mcp_access_url` | `""` = off (set to the live page since 2026-12-17) | the access page base. Non-empty renders the URL key into each service's env file |
| `mcp_access_gateway_tools` | `false` = off (`true` since 2026-12-17) | `true` also renders the tools key, which makes the text name the gateway tools `my_access` / `request_access`. Only effective with the URL (the roles render nothing without it) |

**Both are ON since 2026-12-17** (`/access/` is live and enrols a verified lab address on the first
visit; owner go-ahead the same day). With the switch off (`""` / `false`) the rendered files are byte-identical to before this change (no key at all, not an empty
one); `scripts/test-mcp-access-url.sh` asserts that.

## Where each key is rendered

| role | file on whiteale | keys rendered when `mcp_access_url` is set | restart |
|---|---|---|---|
| `gcbinbase_deploy` | `/etc/gcbinbase-mcp/env` (`templates/gcbinbase-mcp.env.j2`) | `GCBINBASE_MCP_ACCESS_URL`, `GCBINBASE_MCP_ACCESS_GATEWAY_TOOLS=true` (only when the flag is true) | task notifies handler `restart gcbinbase-mcp` |
| `minix_deploy` | `/etc/minix-mcp/env` | `MINIX_MCP_ACCESS_URL`, `MINIX_MCP_ACCESS_GATEWAY_TOOLS=true` | handler `restart minix-mcp` |
| `slurm_mcp_deploy` | `/etc/slurm-mcp/env` | `SLURM_MCP_ACCESS_URL`, `SLURM_MCP_ACCESS_GATEWAY_TOOLS=true` | handler `Restart slurm-mcp` |
| `studyinterface_deploy` | `/etc/studyinterface-mcp/env` | `STUDYINTERFACE_MCP_ACCESS_URL`, `STUDYINTERFACE_MCP_ACCESS_GATEWAY_TOOLS=true` | handler `restart studyinterface-mcp` |
| `mcp_standalone` (LC-BinBase gateway) | `/etc/mcp-standalone/write.env` (`templates/write.env.j2`) | `MCP_ACCESS_URL` only (the gateway has no tools flag) | the role restarts the unit when `write.env` changed |

The four server env files are existing templates that already notify their restart handler, so a
changed variable changes the file and restarts exactly that service. For the gateway, the private
env file (`mcp_standalone_env_file`, supplied by the operator, never in the repo) is not touched:
the key goes into the role-rendered, non-secret `write.env`, which the unit loads after it. The
gateway applies `MCP_ACCESS_URL` to its read endpoint only. The setting names were checked against
each server's merged source (gcbinbase-mcp, minix-mcp, slurm-mcp, studyinterface-mcp
`origin/main`; go-modules `go-assistant-mcp/cmd/server/main.go`).

## Switching it on (later, deliberate)

Set in `ansible/group_vars/all/main.yml` (or pass `-e`):

```yaml
mcp_access_url: https://mcp.metabolomics.us/access/    # absolute https URL, no credentials, no #fragment
mcp_access_gateway_tools: true                          # optional
```

Converge (from `ansible/`; dry run first with `--check`. Some roles suppress the env-file diff
because the file holds secrets, so read the `changed` tasks, not the diff):

```sh
cd ansible
ansible-playbook site.yml --limit kvm-node-12 --tags gcbinbase_deploy,minix_deploy,studyinterface_deploy,slurm_mcp_deploy --check --diff
ansible-playbook site.yml --limit kvm-node-12 --tags gcbinbase_deploy,minix_deploy,studyinterface_deploy,slurm_mcp_deploy
# from a workstation instead of the head itself:
#   add  -e ansible_host=whiteale.fiehnlab.ucdavis.edu -e ansible_user=wohlgemuth
```

One role at a time works the same, e.g. `--tags minix_deploy`. The gateway has its own playbook and
needs the operator-supplied artifacts (it re-installs the binary and private env file it is given,
so pass the artifacts that are currently deployed):

```sh
cd ansible
ansible-playbook playbooks/mcp-standalone.yml \
  -e mcp_standalone_binary_file=/private/path/mcp-standalone \
  -e mcp_standalone_env_file=/private/path/mcp.env
```

Note: if the gateway is currently deployed through `go-modules/scripts/deploy_mcp_standalone.sh`
(a `--user` unit, see `mcp-lc-binbase.md`) and not through this role, `MCP_ACCESS_URL` has to be
set in that unit's environment instead; this variable only reaches the role-managed unit.

Verify after a converge: `systemctl show -p ActiveEnterTimestamp <unit>` moved, and
`grep -c ACCESS /etc/<id>-mcp/env` (a count, never the file contents) is 1 or 2. Rollback: set
`mcp_access_url: ""` and converge again; the keys disappear and the services restart.

## Not managed by this repo (visible drift)

Nothing on whiteale: `meta-mcp` (`roles/meta_mcp_deploy`, keys `META_ACCESS_URL` / `META_ACCESS_GATEWAY_TOOLS`,
no `_MCP_`) and `peakaboo-mcp` (`roles/peakaboo_mcp`, `PEAKABOO_MCP_ACCESS_*`) render the keys from the same
two variables, so set them there, never by hand. The InferWeave gateway runs on futurama
(`futurama-cluster` role `inferweave_gateway`); its `IW_MCP_ACCESS_URL` / `IW_MCP_ACCESS_GATEWAY_TOOLS`
are not rendered by any role yet.

Tests: `bash scripts/test-mcp-access-url.sh` (also run by `scripts/test-all.sh`).
