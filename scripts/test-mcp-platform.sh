#!/usr/bin/env bash
# test-mcp-platform.sh — offline consistency checks for the controller-side MCP
# chores in roles/mcp_portal (Cognito groups, Route53 records, portal publish).
#
#   1. Every group a deploy role names in *_MCP_ALLOWED_GROUPS is listed in
#      mcp_cognito_groups (group_vars/all/main.yml), else nothing creates it.
#   2. Every <id>.mcp.metabolomics.us name in the certbot lineages is in
#      mcp_dns_hosts, else nothing creates its A record.
#   3. The three task files gate themselves on their own tag (a `never` tag
#      cannot work: the role's inherited tags would select it) and never delete.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }
GV=ansible/group_vars/all/main.yml
R=ansible/roles

echo "allowed groups are all created"
groups=$(grep -rhE '^[a-z_]*mcp_allowed_groups:|MCP_ALLOWED_GROUPS:' "$R"/*_deploy/defaults/main.yml \
  | grep -v '{{' | sed -E 's/^[^:]*:[[:space:]]*//' | tr ',' '\n' | sed 's/[[:space:]]//g' | sort -u)
[ -n "$groups" ] || bad "found no *_ALLOWED_GROUPS in the deploy roles"
for g in $groups; do
  grep -qE "name: ${g}[ ,]" "$GV" && ok "group $g" || bad "group $g is named by a deploy role but missing from mcp_cognito_groups"
done

echo "mcp hostnames have DNS records"
hosts=$(grep -hoE '[a-z0-9-]+(\.[a-z0-9-]+)*\.?mcp\.metabolomics\.us|^ *- mcp\.metabolomics\.us' "$R/certbot/defaults/main.yml" \
  | sed -E 's/^ *- //' | grep -v '^acme-challenge' | sort -u)
for h in $hosts; do
  grep -qE "^  - $h\$" "$GV" && ok "dns $h" || bad "$h is in the certbot lineages but missing from mcp_dns_hosts"
done

echo "gated vhost certs are issued"
NG=$R/nginx/defaults/main.yml
for c in $(sed -n '/^nginx_prereq_certs:/,/^[a-z]/p' "$NG" | grep -oE '^  - [a-z0-9.-]+\.mcp\.metabolomics\.us$' | sed 's/^  - //'); do
  grep -qE "^  - name: $c\$" "$R/certbot/defaults/main.yml" && ok "cert $c issued" || bad "$c is in nginx_prereq_certs but no certbot lineage issues it"
done

echo "task gates"
T=$R/mcp_portal/tasks
for pair in publish:mcp_portal_publish cognito_groups:mcp_cognito_groups dns:mcp_dns; do
  f=${pair%%:*}; tag=${pair##*:}
  grep -q "'$tag' in ansible_run_tags" "$T/$f.yml" && ok "$f.yml gated on $tag" || bad "$f.yml is not gated on $tag"
  grep -q "tags: \[$tag\]" "$T/main.yml" && ok "main.yml tags $f" || bad "main.yml does not tag $f with $tag"
done
if grep -qE 'delete-group|delete-user|state: absent|delete-' "$T/cognito_groups.yml" "$T/dns.yml"; then
  bad "cognito_groups.yml/dns.yml contain a delete"
else ok "no delete in cognito_groups.yml/dns.yml"; fi

exit $fail
