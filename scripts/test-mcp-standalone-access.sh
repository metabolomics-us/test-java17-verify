#!/usr/bin/env bash
# test-mcp-standalone-access.sh — offline checks for the request_access settings
# (access.env) in roles/mcp_standalone.
#
#   1. Off by default: access.env writes NO MCP_ACCESS_* key (an empty or partial
#      all-or-none database set must never exist).
#   2. Enabled: access.env carries the non-secret keys, follows the write tier's database
#      variables, and never the password.
#   3. Enabling with missing/invalid inputs or without the password key NAME fails the play.
#   4. The unit loads access.env last.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROLE="$ROOT/ansible/roles/mcp_standalone"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp:?}"' EXIT

echo "access.env rendering"
python3 - "$ROLE" <<'PY' || fail=1
import sys, yaml
from jinja2 import Environment
role = sys.argv[1]
d = yaml.safe_load(open(role + "/defaults/main.yml"))
env = Environment(trim_blocks=True, lstrip_blocks=True)
env.filters["bool"] = lambda v: v is True or str(v).lower() in ("true", "yes", "1")
tpl = env.from_string(open(role + "/templates/access.env.j2").read())
rc = 0
def check(c, m):
    global rc
    print(("  ok: " if c else "  FAIL: ") + m)
    if not c: rc = 1
check(d["mcp_access_enabled"] is False, "mcp_access_enabled defaults to false")
check(d["mcp_access_mail_fallback"] == "", "no default mail fallback")
for k in ("host", "port", "name", "sslmode"):
    check(d["mcp_access_database_" + k] == "{{ mcp_write_database_%s }}" % k, f"database {k} defaults to the write tier's")
off = tpl.render(ansible_managed="x", **d)
check(not [l for l in off.splitlines() if l and not l.startswith("#")], "disabled: no key at all")
check("MCP_ACCESS_DATABASE" not in "".join(l for l in off.splitlines() if not l.startswith("#")), "disabled: no MCP_ACCESS_DATABASE_* key")
vals = {**d, "mcp_access_enabled": True, "mcp_access_database_port": 5432, "mcp_access_database_host": "h", "mcp_access_database_name": "n",
        "mcp_access_database_sslmode": "disable", "mcp_access_mail_fallback": "a@b.example"}
on = tpl.render(ansible_managed="x", **vals)
for want in ("MCP_ACCESS_DATABASE_HOST=h", "MCP_ACCESS_DATABASE_PORT=5432", "MCP_ACCESS_DATABASE_DATABASE=n",
             "MCP_ACCESS_DATABASE_USER=mcp_gateway_access", "MCP_ACCESS_DATABASE_SSLMODE=disable",
             "MCP_ACCESS_POOL_MAX=2", "MCP_ACCESS_MAIL_FALLBACK=a@b.example"):
    check(want in on.splitlines(), f"enabled: {want}")
check("PORTAL_URL" not in on, "enabled: no portal URL line unless set")
check("MCP_ACCESS_PORTAL_URL=https://p.example" in tpl.render(ansible_managed="x", **{**vals, "mcp_access_portal_url": "https://p.example"}),
      "enabled: portal URL written when set")
for s in d["mcp_access_required_secret_keys"]:
    check(s + "=" not in on, f"enabled: {s} is never written by the role")
raise SystemExit(rc)
PY

echo "enabling with bad inputs fails the play"
cat > "$tmp/play.yml" <<EOT
- hosts: localhost
  connection: local
  gather_facts: false
  become: false
  vars:
    mcp_standalone_binary_file: "$tmp/bin"
    mcp_standalone_env_file: "$tmp/env"
  roles:
    - role: $ROLE
EOT
: > "$tmp/bin"
printf 'LCB_DATABASE_HOST=x\nMCP_ACCESS_DATABASE_PASSWORD=\n' > "$tmp/env"   # password line is EMPTY
run(){ (cd "$ROOT/ansible" && ANSIBLE_ROLES_PATH="$ROOT/ansible/roles" ansible-playbook -i localhost, "$tmp/play.yml" -e mcp_access_enabled=true "$@" 2>&1); }
good=(-e mcp_write_database_host=h -e mcp_write_database_name=n -e mcp_access_mail_fallback=a@b.example)
out="$(run)"; rc=$?
[ $rc -ne 0 ] && grep -q "mcp_access_enabled needs" <<<"$out" && ok "defaults (no host, no fallback): assertion fails" || { bad "no assertion on defaults"; echo "$out" | tail -6; }
out="$(run "${good[@]}")"; rc=$?
[ $rc -ne 0 ] && grep -q "Missing from it: MCP_ACCESS_DATABASE_PASSWORD" <<<"$out" && ok "empty password line: key name reported missing" || { bad "missing password key not reported"; echo "$out" | tail -6; }
# With the password present the only thing left to fail is the value under test:
# "Missing from it: none" proves the secret check passed and something else refused.
printf 'LCB_DATABASE_HOST=x\nMCP_ACCESS_DATABASE_PASSWORD=not-a-real-password\n' > "$tmp/env"
for badv in "mcp_access_mail_fallback=Name <a@b.example>" "mcp_access_mail_fallback=nobody" "mcp_access_pool_max=5" "mcp_access_pool_max=0" "mcp_access_portal_url=http://x.example"; do
  out="$(run "${good[@]}" -e "$badv")"; rc=$?
  [ $rc -ne 0 ] && grep -q "mcp_access_enabled needs" <<<"$out" && grep -q "Missing from it: none" <<<"$out" && ok "rejected: $badv" || { bad "accepted: $badv"; echo "$out" | tail -4; }
done

echo "unit"
grep -qF "EnvironmentFile=-/etc/mcp-standalone/access.env" "$ROLE/files/mcp-standalone.service" \
  && ok "unit loads access.env" || bad "unit does not load access.env"
awk '/^EnvironmentFile=/{n++; l[n]=$0} END{exit !(n==3 && l[3] ~ /access.env/)}' "$ROLE/files/mcp-standalone.service" \
  && ok "access.env is loaded last" || bad "access.env is not last"
grep -q "mcp_access_environment.changed" "$ROLE/tasks/main.yml" && ok "a changed access.env restarts the service" || bad "access.env change does not restart"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
