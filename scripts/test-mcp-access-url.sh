#!/usr/bin/env bash
#
# test-mcp-access-url.sh -- offline render test for the "access required" settings of the MCP servers
# (mcp_access_url / mcp_access_gateway_tools in group_vars/all/main.yml; docs/runbooks/mcp-access-url.md).
# Renders the five role templates with the REAL group_vars defaults and asserts:
#   * group_vars holds "" (off) or the live access page, and a boolean flag;
#   * with the switch off, every rendered file is byte-identical to the same template with the access block
#     (the tail starting at `{% if mcp_access_url`) removed, i.e. the pre-feature template: switching the
#     feature off changes nothing;
#   * with mcp_access_url set the URL key appears (and the tools key only when the flag is true,
#     never without the URL); the gateway gets MCP_ACCESS_URL only (it has no tools flag).
# Jinja options match Ansible's defaults (trim_blocks on).
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"

# jinja2/yaml live in ansible's interpreter when the system python3 lacks them (e.g. Homebrew ansible).
PY=python3
if ! python3 -c 'import jinja2, yaml' 2>/dev/null && command -v ansible >/dev/null 2>&1; then
  PY="$(head -1 "$(command -v ansible)" | sed 's/^#!//')"
fi
"$PY" - "$ROOT" <<'PY'
import sys
import jinja2, yaml

root = sys.argv[1]
yaml.SafeLoader.add_constructor("!vault", lambda loader, node: "<vaulted>")
gv = yaml.safe_load(open(f"{root}/ansible/group_vars/all/main.yml"))
fail = 0
def check(ok, msg):
    global fail
    print(("  ok: " if ok else "  FAIL: ") + msg)
    fail |= not ok

# The switch is ON since 2026-12-17. group_vars may hold only the live page or "" (off), and a real
# boolean; everything below renders with the switch forced OFF and then turned on per case, so the
# off-state stays proven byte-identical to the pre-feature templates whatever group_vars says.
check(gv.get("mcp_access_url") in ("", "https://mcp.metabolomics.us/access/"),
      "group_vars mcp_access_url is empty (off) or the live access page")
check(isinstance(gv.get("mcp_access_gateway_tools"), bool), "group_vars mcp_access_gateway_tools is a boolean")
check("#" not in gv.get("mcp_access_url", ""), "group_vars mcp_access_url has no fragment (the servers add #server-<id>)")
gv["mcp_access_url"] = ""
gv["mcp_access_gateway_tools"] = False

def env():
    e = jinja2.Environment(undefined=jinja2.StrictUndefined, trim_blocks=True, keep_trailing_newline=True)  # as the template module
    # Ansible's `bool` filter (not part of plain jinja2).
    e.filters["bool"] = lambda v: v if isinstance(v, bool) else str(v).strip().lower() in ("1", "true", "yes", "on")
    return e

import re
def base_text(rel):
    """The template as it was before this feature: the access block is the tail of each template."""
    src = open(f"{root}/{rel}").read()
    stripped = re.sub(r"\{% if mcp_access_url.*\Z", "", src, flags=re.S)
    return stripped if stripped != src else None

URL = "https://mcp.metabolomics.us/access/"
ctx_env = {"SOME_KEY": "some-value", "OTHER_KEY": "1"}
roles = [
    ("gcbinbase_deploy", "gcbinbase-mcp.env.j2", "GCBINBASE_MCP", "gcbinbase_mcp_env"),
    ("minix_deploy", "minix-mcp.env.j2", "MINIX_MCP", "minix_mcp_env"),
    ("slurm_mcp_deploy", "slurm-mcp.env.j2", "SLURM_MCP", "slurm_mcp_env"),
    ("studyinterface_deploy", "studyinterface-mcp.env.j2", "STUDYINTERFACE_MCP", "studyinterface_mcp_env"),
    ("peakaboo_mcp", "peakaboo-mcp.env.j2", "PEAKABOO_MCP", "peakaboo_mcp_env"),
    ("meta_mcp_deploy", "meta-mcp.env.j2", "META", "meta_mcp_env"),  # keys are META_ACCESS_*, no _MCP_
]
for role, tmpl, pre, envvar in roles:
    rel = f"ansible/roles/{role}/templates/{tmpl}"
    src = open(f"{root}/{rel}").read()
    def render(**over):
        c = dict(gv); c.update({envvar: ctx_env, "ansible_managed": "managed", "meta_mcp_revision": "", "vault_meta_inferweave_api_key": "k"}); c.update(over)
        return env().from_string(src).render(**c)
    off = render()
    check(f"{pre}_ACCESS" not in off, f"{role}: no access keys with the group_vars defaults")
    base = base_text(rel)
    if base is not None:
        c = dict(gv); c.update({envvar: ctx_env, "ansible_managed": "managed", "meta_mcp_revision": "", "vault_meta_inferweave_api_key": "k"})
        check(off == env().from_string(base).render(**c), f"{role}: default render is byte-identical to the template without the access block")
    else:
        check(False, f"{role}: access block not found at the end of the template")
    check(f"{pre}_ACCESS" not in render(mcp_access_gateway_tools=True), f"{role}: tools flag alone (no URL) renders nothing")
    check(f"{pre}_ACCESS" not in render(mcp_access_url=""), f"{role}: empty URL renders nothing")
    on = render(mcp_access_url=URL)
    check(f"\n{pre}_ACCESS_URL={URL}\n" in on or on.startswith(f"{pre}_ACCESS_URL={URL}\n"), f"{role}: URL rendered when set")
    check(f"{pre}_ACCESS_GATEWAY_TOOLS" not in on, f"{role}: tools key absent while the flag is false")
    on2 = render(mcp_access_url=URL, mcp_access_gateway_tools=True)
    check(f"\n{pre}_ACCESS_GATEWAY_TOOLS=true\n" in on2, f"{role}: tools key rendered when the flag is true")
    check("SOME_KEY=some-value" in on2, f"{role}: existing env keys still rendered")

# LC-BinBase gateway: non-secret write.env, loaded after the private env file.
rel = "ansible/roles/mcp_standalone/templates/write.env.j2"
src = open(f"{root}/{rel}").read()
d = yaml.safe_load(open(f"{root}/ansible/roles/mcp_standalone/defaults/main.yml"))
def rgw(**over):
    c = dict(gv); c.update(d); c.update({"ansible_managed": "managed"})
    for k, v in d.items():  # resolve only the role defaults' own templated values
        if isinstance(v, str) and "{{" in v:
            c[k] = env().from_string(v).render(**c)
    c.update(over)
    return env().from_string(src).render(**c)
off = rgw()
check("MCP_ACCESS_URL" not in off and "MCP_WRITE_ENABLED=0" in off, "mcp_standalone: write.env unchanged with defaults")
base = base_text(rel)
check(base is not None and off == env().from_string(base).render(**{**gv, **d, "mcp_write_aws_region": "us-west-2", "ansible_managed": "managed"}),
      "mcp_standalone: default write.env byte-identical to the template without the access block")
on = rgw(mcp_access_url=URL)
check(f"\nMCP_ACCESS_URL={URL}\n" in on, "mcp_standalone: MCP_ACCESS_URL rendered when set")
check("MCP_ACCESS_GATEWAY_TOOLS" not in rgw(mcp_access_url=URL, mcp_access_gateway_tools=True), "mcp_standalone: no tools key (gateway has none)")
check("MCP_ACCESS_URL" in rgw(mcp_access_url=URL, mcp_write_enabled=True, mcp_write_oauth_client_ids="x"), "mcp_standalone: URL also rendered with write enabled")
sys.exit(fail)
PY
