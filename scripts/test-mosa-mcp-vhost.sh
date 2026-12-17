#!/usr/bin/env bash
# Offline checks of roles/nginx/files/conf.d/mosa-mcp.conf (mosa.mcp.metabolomics.us), in the
# style of test-slurm-mcp-vhost.sh: MCP routes proxied with identity headers cleared, the upload
# route PUT-only with large streamed bodies, no website and no oauth2-proxy, everything else 404.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONF="$ROOT/ansible/roles/nginx/files/conf.d/mosa-mcp.conf"
fail=0
echo "mosa-mcp.conf location split"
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

proxied = ("= /healthz", "^~ /.well-known/oauth-protected-resource", "= /mcp", "/mcp/", "/upload/")
check(set(locs) == set(proxied) | {"/"}, "no unexpected location blocks: " + ", ".join(sorted(locs)))
check("return 404;" in locs["/"], "everything else is 404 (no website)")
check("auth_request" not in srv and "oauth2" not in srv, "no oauth2-proxy / auth_request")
for name in proxied:
    body = locs[name]
    check("proxy_pass http://mosa_mcp_backend;" in body, f"{name} proxies to mosa_mcp_backend")
    for h in ("X-Auth-Request-Access-Token", "X-Auth-Request-Email"):
        check(f'proxy_set_header {h} "";' in body, f"{name} clears {h}")
up = locs["/upload/"]
check("limit_except PUT { deny all; }" in up, "/upload/ allows only PUT")
check("client_max_body_size 4g;" in up, "/upload/ accepts 4 GB bodies")
check("proxy_request_buffering off;" in up, "/upload/ streams the body")
check("access_log off;" in up, "/upload/ keeps the token URL out of the access log")
check(re.search(r"proxy_(read|send)_timeout\s+3600s;", up) is not None, "/upload/ has long timeouts")
check(re.search(r"^    client_max_body_size 256k;", srv, re.M) is not None, "the server default body limit stays small")
for name in ("= /mcp", "/mcp/"):
    check("proxy_buffering off;" in locs[name] and "proxy_read_timeout    3600s;" in locs[name], f"{name} keeps streaming settings")
    check("return 400;" in plocs.get(name, ""), f"port 80 {name} is refused, never redirected")
check("Strict-Transport-Security" in srv, "HSTS")
check(re.search(r"ssl_ciphers [^;]*;", srv) and "CBC" not in srv and "SHA:" not in srv, "AEAD-only TLS 1.2 ciphers")
sys.exit(rc)
PY
role="$ROOT/ansible/roles/mosa_mcp_deploy"
grep -q 'server 127.0.0.1:8095;' "$CONF" && grep -q '^mosa_mcp_port: 8095$' "$role/defaults/main.yml" \
  && echo "  ok: upstream port matches the service" || { echo "  FAIL: service port mismatch"; fail=1; }
[ "$fail" = 0 ] && echo "ALL PASS" || { echo "FAILED"; exit 1; }
