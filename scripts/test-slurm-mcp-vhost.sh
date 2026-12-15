#!/usr/bin/env bash
# Offline checks of roles/nginx/files/conf.d/slurm-mcp.conf (slurm.mcp.metabolomics.us), in the
# style of test-mcp-portal.sh: MCP routes ungated, the website gated by oauth2-proxy, the access
# token never readable by a browser, and the auth headers the app trusts set only by nginx.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONF="$ROOT/ansible/roles/nginx/files/conf.d/slurm-mcp.conf"
fail=0
echo "slurm-mcp.conf location split"
python3 - "$CONF" <<'PY' || fail=1
import re, sys
text = open(sys.argv[1]).read()
blocks = re.split(r"\n(?=server \{)", text)
srv = next((b for b in blocks if "listen 443" in b), None)
plain = next((b for b in blocks if "listen 80;" in b), None)
if srv is None or plain is None:
    print("  FAIL: missing a server block"); sys.exit(1)

def locations(body):
    out = {}
    for m in re.finditer(r"^    location (= |\^~ |~ )?(\S+) \{", body, re.M):
        start = m.end(); depth, j = 1, start
        while depth:
            c = body[j]; depth += (c == "{") - (c == "}"); j += 1
        out[((m.group(1) or "").strip() + " " + m.group(2)).strip()] = body[start:j - 1]
    return out

locs, plocs = locations(srv), locations(plain)
rc = 0
def check(cond, msg):
    global rc
    print(("  ok: " if cond else "  FAIL: ") + msg)
    if not cond: rc = 1

ungated = ("= /healthz", "^~ /.well-known/oauth-protected-resource", "= /.well-known/slurm-mcp-seal-key.json",
           "= /tools/slurm-mcp-seal.py", "= /mcp", "/mcp/")
check(set(locs) == set(ungated) | {"= /oauth2/auth", "= /oauth2/callback", "/oauth2/", "/"},
      "no unexpected location blocks: " + ", ".join(sorted(locs)))
for name in ungated:
    body = locs[name]
    check("proxy_pass http://slurm_mcp_backend;" in body, f"{name} proxies to slurm_mcp_backend")
    check("auth_request" not in body, f"{name} stays ungated")
    for h in ("X-Auth-Request-Access-Token", "X-Auth-Request-Email"):
        check(f'proxy_set_header {h} "";' in body, f"{name} clears {h} (a client cannot inject it)")
site = locs["/"]
check("auth_request /oauth2/auth;" in site and "error_page 401 = /oauth2/sign_in;" in site, "/ (website) is gated")
check("proxy_set_header X-Auth-Request-Access-Token $slurm_token;" in site
      and "auth_request_set $slurm_token $upstream_http_x_auth_request_access_token;" in site,
      "/ passes the token from oauth2-proxy only")
check("proxy_set_header X-Auth-Request-Email $slurm_email;" in site, "/ passes the email from oauth2-proxy only")
check("auth_request" not in srv.split("location", 1)[0], "no server-level auth_request")
check("internal;" in locs["= /oauth2/auth"], "/oauth2/auth is internal (token headers not readable)")
for endpoint in ("= /oauth2/callback", "/oauth2/"):
    check("proxy_hide_header X-Auth-Request-Access-Token;" in locs[endpoint], f"{endpoint} never exposes the access token")
for name in ("= /oauth2/auth", "= /oauth2/callback", "/oauth2/"):
    check("proxy_pass http://127.0.0.1:4184;" in locs[name], f"{name} reaches oauth2-proxy-slurm-mcp")
    check("X-Auth-Request-Redirect" not in locs[name], f"{name} does not set X-Auth-Request-Redirect")
check("access_log off;" in locs["= /oauth2/callback"], "the OAuth callback (code in the query) is not logged")
for name in ("= /mcp", "/mcp/"):
    check("proxy_buffering off;" in locs[name] and "proxy_read_timeout    3600s;" in locs[name], f"{name} keeps streaming settings")
    check("return 400;" in plocs.get(name, ""), f"port 80 {name} is refused, never redirected")
check("Strict-Transport-Security" in srv, "HSTS")
check(re.search(r"ssl_ciphers [^;]*;", srv) and "CBC" not in srv and "SHA:" not in srv, "AEAD-only TLS 1.2 ciphers")
sys.exit(rc)
PY
role="$ROOT/ansible/roles/slurm_mcp_deploy"
grep -q '^OAUTH2_PROXY_HTTP_ADDRESS={{ slurm_mcp_oauth2_listen }}$' "$role/templates/oauth2-proxy-slurm-mcp.env.j2" \
  && grep -q 'slurm_mcp_oauth2_listen: "127.0.0.1:4184"' "$role/defaults/main.yml" \
  && echo "  ok: oauth2-proxy listens on the port the vhost uses" || { echo "  FAIL: oauth2-proxy port mismatch"; fail=1; }
grep -q 'server 127.0.0.1:8087;' "$CONF" && grep -q '^slurm_mcp_port: 8087$' "$role/defaults/main.yml" \
  && echo "  ok: upstream port matches the service" || { echo "  FAIL: service port mismatch"; fail=1; }
[ "$fail" = 0 ] && echo "ALL PASS" || { echo "FAILED"; exit 1; }
