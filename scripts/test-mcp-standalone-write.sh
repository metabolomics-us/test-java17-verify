#!/usr/bin/env bash
# test-mcp-standalone-write.sh — offline checks for the guarded job-scheduling switch
# (/mcp-write) in roles/mcp_standalone and roles/mcp.
#
#   1. Off by default: write.env pins MCP_WRITE_ENABLED=0 and carries nothing else.
#   2. Enabled: write.env carries the non-secret settings and NO secret key.
#   3. Enabling without the required vars or secret key names FAILS THE PLAY at the
#      first tasks (run against localhost; the assert fires before any change).
#   4. The unit loads write.env last; the Slurm role requires the write keys only when on.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROLE="$ROOT/ansible/roles/mcp_standalone"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "write.env rendering"
python3 - "$ROLE" <<'PY' || fail=1
import sys, yaml
from jinja2 import Environment
role = sys.argv[1]
d = yaml.safe_load(open(role + "/defaults/main.yml"))
env = Environment(trim_blocks=True, lstrip_blocks=True)
env.filters["bool"] = lambda v: v is True or str(v).lower() in ("true", "yes", "1")  # ansible's filter
tpl = env.from_string(open(role + "/templates/write.env.j2").read())
rc = 0
def check(c, m):
    global rc
    print(("  ok: " if c else "  FAIL: ") + m)
    if not c: rc = 1
check(d["mcp_write_enabled"] is False, "mcp_write_enabled defaults to false")
off = tpl.render(ansible_managed="x", **d)
check("MCP_WRITE_ENABLED=0" in off and "MCP_WRITE_ENABLED=1" not in off, "disabled: switch pinned to 0")
check(sum(1 for l in off.splitlines() if l and not l.startswith("#")) == 1, "disabled: nothing else is set")
on = tpl.render(ansible_managed="x", **{**d, "mcp_write_enabled": True, "mcp_write_oauth_client_ids": "cid1,cid2",
                "mcp_write_database_host": "h", "mcp_write_aws_region": "us-west-2", "mcp_write_database_name": "n", "mcp_write_database_user": "u",
                "mcp_write_database_sslmode": "disable"})
for want in ("MCP_WRITE_ENABLED=1", "MCP_WRITE_RESOURCE_URI=https://mcp.metabolomics.us/mcp-write",
             "MCP_WRITE_SCOPE=mcp/write", "SCHEDULE_QUEUE_NAME=StasisScheduleQueue-prod_FARGATE",
             "MCP_WRITE_OAUTH_CLIENT_IDS=cid1,cid2", "MCP_WRITE_DATABASE_HOST=h", "AWS_REGION=us-west-2",
             "MCP_WRITE_DATABASE_DATABASE=n", "MCP_WRITE_DATABASE_USER=u",
             "MCP_WRITE_DATABASE_SSLMODE=disable"):
    check(want in on, f"enabled: {want}")
check(d["mcp_ops_enabled"] is False and "MCP_OPS_ENABLED" not in on, "mcp_ops_enabled defaults to false and writes nothing")
ops = tpl.render(ansible_managed="x", **{**d, "mcp_write_enabled": True, "mcp_ops_enabled": True, "mcp_write_oauth_client_ids": "c"})
check("MCP_OPS_ENABLED=1" in ops, "ops enabled: MCP_OPS_ENABLED=1")
for secret in d["mcp_write_required_secret_keys"]:
    check(secret + "=" not in on, f"enabled: {secret} is never written by the role")
raise SystemExit(rc)
PY

echo "enabling without required inputs fails the play"
cat > "$tmp/play.yml" <<EOF
- hosts: localhost
  connection: local
  gather_facts: false
  become: false
  vars:
    mcp_standalone_binary_file: "$tmp/bin"
    mcp_standalone_env_file: "$tmp/env"
  roles:
    - role: $ROLE
EOF
: > "$tmp/bin"
printf 'LCB_DATABASE_HOST=x\nMCP_WRITE_DATABASE_PASSWORD=\n' > "$tmp/env"   # password line is EMPTY
out="$(cd "$ROOT/ansible" && ANSIBLE_ROLES_PATH="$ROOT/ansible/roles" ansible-playbook -i localhost, "$tmp/play.yml" \
  -e mcp_write_enabled=true 2>&1)"; rc=$?
[ $rc -ne 0 ] && echo "$out" | grep -q "mcp_write_enabled needs" && ok "no client ids/DB settings: assertion fails" || { bad "enabled with defaults did not fail on the assertion"; echo "$out" | tail -8; }
out="$(cd "$ROOT/ansible" && ANSIBLE_ROLES_PATH="$ROOT/ansible/roles" ansible-playbook -i localhost, "$tmp/play.yml" \
  -e mcp_write_enabled=true -e mcp_write_oauth_client_ids=c -e mcp_write_database_host=h \
  -e mcp_write_database_name=n -e mcp_write_database_user=u 2>&1)"; rc=$?
[ $rc -ne 0 ] && echo "$out" | grep -q "Missing from it: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, MCP_WRITE_DATABASE_PASSWORD" \
  && ok "vars set but secret key names absent/empty: assertion names them" || { bad "missing secret key names not reported"; echo "$out" | tail -8; }

echo "unit and Slurm role"
grep -qF "EnvironmentFile=-/etc/mcp-standalone/write.env" "$ROLE/files/mcp-standalone.service" \
  && ok "unit loads write.env" || bad "unit does not load write.env"
awk '/^EnvironmentFile=/{n++; l[n]=$0} END{exit !(n>=2 && l[2] ~ /write.env/)}' "$ROLE/files/mcp-standalone.service" \
  && ok "write.env is loaded after the private env (wins)" || bad "write.env is not last"
python3 - "$ROOT/ansible/roles/mcp/defaults/main.yml" <<'PY' || fail=1
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
assert d["mcp_write_enabled"] is False, "mcp role write switch must default off"
assert "AWS_SECRET_ACCESS_KEY" in d["mcp_write_required_env_keys"]
assert "mcp_write_required_env_keys" in d["mcp_effective_required_env_keys"]
print("  ok: mcp role: write off by default, write keys required only when on")
PY

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
