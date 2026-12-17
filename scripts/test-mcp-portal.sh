#!/usr/bin/env bash
# test-mcp-portal.sh — offline checks for the MCP portal on mcp.metabolomics.us.
#
# Two things must hold together, and each one fails quietly:
#
#   1. mcp.conf serves the portal from /srv/mcp-portal WITHOUT taking the MCP
#      endpoint with it. Every route the backend answers today (go-assistant-mcp
#      server/http.go: /mcp, /healthz, /metrics, /.well-known/oauth-protected-resource
#      and its /mcp suffix) must still reach mcp_backend (or the 404 for /metrics),
#      and the static fallback must not proxy. Restated here because there is no
#      nginx binary in the gate image (see test-nginx-conf-d.sh).
#   2. The status generator probes real HTTP endpoints and writes status.json
#      atomically with the fields the portal's Status page reads, and publishes
#      ids only (never the probed URL, which can be a loopback port).
#
# Real HTTP servers on loopback stand in for the MCP backends: no mocks.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$ROOT/ansible/roles/nginx/files/conf.d/mcp.conf"
ROLE="$ROOT/ansible/roles/mcp_portal"
GEN="$ROLE/files/mcp-portal-status.py"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

for f in "$CONF" "$GEN" "$ROLE/tasks/main.yml" "$ROLE/defaults/main.yml"; do
  [ -f "$f" ] || { bad "$f missing"; exit 1; }
done

echo "mcp.conf location split"
python3 - "$CONF" <<'PY' || fail=1
import re, sys
text = open(sys.argv[1]).read()
# The 443 server block is the one with `listen 443`.
blocks = re.split(r"\n(?=server \{)", text)
srv = next((b for b in blocks if "listen 443" in b), None)
if srv is None:
    print("  FAIL: no 443 server block"); sys.exit(1)

def locations(body):
    out, i = {}, 0
    for m in re.finditer(r"^    location (= |\^~ |~ )?(\S+) \{", body, re.M):
        start = m.end()
        depth, j = 1, start
        while depth:
            c = body[j]
            depth += (c == "{") - (c == "}")
            j += 1
        out[((m.group(1) or "").strip() + " " + m.group(2)).strip()] = body[start:j - 1]
    return out

locs = locations(srv)
rc = 0
def check(cond, msg):
    global rc
    print(("  ok: " if cond else "  FAIL: ") + msg)
    if not cond: rc = 1

check("root /srv/mcp-portal;" in srv, "static root is /srv/mcp-portal")
for name in ("= /mcp", "/mcp/", "= /mcp-write", "/mcp-write/", "= /.well-known/oauth-protected-resource/mcp-write",
             "/.well-known/", "= /healthz", "= /federation/directory"):
    check(name in locs and "proxy_pass http://mcp_backend;" in locs[name], f"{name} proxies to mcp_backend")
check("= /metrics" in locs and "return 404" in locs["= /metrics"], "/metrics stays 404")
check("= /nginx-healthz" in locs, "/nginx-healthz stays nginx-only")
static = locs.get("/", "")
check("try_files $uri $uri/ =404;" in static, "fallback serves static files with try_files and a 404")
check("proxy_pass" not in static, "fallback never proxies")
check("= /status.json" in locs and "no-store" in locs["= /status.json"], "status.json is never cached")
check("proxy_pass" not in locs.get("= /status.json", ""), "status.json is static")
CONNECT = ("= /connect.html", "= /connect.json", "= /style.css", "= /favicon.svg",
           "= /navigation.js", "= /actions.js")
check(set(locs) == {"= /healthz", "= /nginx-healthz", "= /metrics", "= /mcp", "/mcp/",
                    "/.well-known/", "/", "= /status.json", "= /404.html",
                    "= /mcp-write", "/mcp-write/", "= /.well-known/oauth-protected-resource/mcp-write",
                    "= /oauth2/auth", "= /oauth2/callback", "= /oauth2/sign_in", "/oauth2/",
                    "= /federation-catalog.json", "= /federation/directory", *CONNECT},
      "no unexpected location blocks: " + ", ".join(sorted(locs)))
# Cognito login: ONLY the human portal pages are gated. Every backend/MCP route must
# stay ungated, or browser-less MCP clients (OAuth bearer tokens) get a login redirect.
for name in ("= /healthz", "= /nginx-healthz", "= /metrics", "= /mcp", "/mcp/", "/.well-known/",
             "= /mcp-write", "/mcp-write/", "= /.well-known/oauth-protected-resource/mcp-write",
             "= /404.html", "= /oauth2/auth", "= /oauth2/callback", "= /oauth2/sign_in", "/oauth2/",
             "= /federation-catalog.json", "= /federation/directory", *CONNECT):
    check("auth_request" not in locs[name], f"{name} stays ungated (no auth_request)")
for name in CONNECT:
    check("proxy_pass" not in locs[name] and "try_files $uri =404;" in locs[name] and "limit_except GET { deny all; }" in locs[name],
          f"{name} is a public static GET-only file, never proxied")
check("proxy_pass" not in locs["= /federation-catalog.json"] and "try_files $uri =404;" in locs["= /federation-catalog.json"],
      "federation-catalog.json is a static file, never proxied")
# The access catalog carries owner emails, so it is NOT an ungated location here: without
# the token include it falls through to `location /` and the portal login.
check(re.search(r"location[^{]*access-catalog", srv) is None,
      "mcp.conf has no /access-catalog.json location (login-gated by `/` unless the token include adds one)")
for name in ("/", "= /status.json"):
    check("auth_request /oauth2/auth;" in locs[name] and "error_page 401 = /oauth2/sign_in;" in locs[name],
          f"{name} (portal) is gated by oauth2-proxy")
check("auth_request" not in srv.split("location", 1)[0], "no server-level auth_request (would gate everything)")
check("internal;" in locs["= /oauth2/auth"], "direct requests cannot read oauth2-proxy token headers")
for endpoint in ("= /oauth2/callback", "/oauth2/"):
    check("proxy_hide_header X-Auth-Request-Access-Token;" in locs[endpoint],
          f"{endpoint} never exposes the access token")
check("include /etc/nginx/mcp/portal-admin-api*.inc;" in srv, "MCP admin routing stays in a separate include")

for name in ("= /oauth2/auth", "= /oauth2/callback", "/oauth2/"):
    check("proxy_pass http://127.0.0.1:4183;" in locs[name], f"{name} reaches oauth2-proxy-mcp-portal")
# oauth2-proxy treats X-Auth-Request-Redirect as the destination to send the
# browser to once the request is done. Echoing $request_uri back into it makes
# /oauth2/sign_out redirect to itself: the browser loops until it gives up with
# "too many redirects" and the user is never logged out. The auth subrequest gets
# the header from nginx's auth_request module on its own, so nothing needs to set
# it by hand here.
for name in ("= /oauth2/auth", "= /oauth2/callback", "/oauth2/"):
    check("X-Auth-Request-Redirect" not in locs[name],
          f"{name} does not echo the request URI back as the redirect target (sign-out would loop)")
# ...but the sign-in PAGE (exact location, not the /oauth2/ prefix that serves sign_out)
# hands oauth2-proxy the URL that was asked for, so a deep link survives the login.
# The value comes from a map that blanks /oauth2/* paths and is otherwise $request_uri,
# a same-origin path; never a scheme://host built from request headers (open redirect).
si = locs["= /oauth2/sign_in"]
check("proxy_set_header X-Auth-Request-Redirect $mcp_portal_signin_rd;" in si,
      "/oauth2/sign_in passes the requested URL as the post-login redirect")
check("proxy_pass http://127.0.0.1:4183;" in si and "proxy_hide_header X-Auth-Request-Access-Token;" in si,
      "/oauth2/sign_in reaches oauth2-proxy and never exposes the access token")
m = re.search(r"map \$request_uri \$mcp_portal_signin_rd \{(.*?)\}", text, re.S)
check(m is not None and re.search(r"^\s*default\s+\$request_uri;", m.group(1), re.M) is not None
      and re.search(r'^\s*~\^/oauth2/\s+"";', m.group(1), re.M) is not None,
      "the redirect map is $request_uri, blank for /oauth2/ paths")
check("$host" not in m.group(1) and "$http_" not in m.group(1), "the redirect map uses no client-supplied host")
# SSE: the MCP locations keep buffering off and the long read timeout.
for name in ("= /mcp", "/mcp/", "= /mcp-write", "/mcp-write/"):
    check("proxy_buffering off;" in locs[name] and "proxy_read_timeout    3600s;" in locs[name],
          f"{name} keeps streaming settings")
sys.exit(rc)
PY

echo "portal-admin-api.inc.j2 (access-request routes; behaviour is proven in test-mcp-portal-nginx.sh)"
python3 - "$ROLE/templates/portal-admin-api.inc.j2" <<'PY' || fail=1
import re, sys
t = open(sys.argv[1]).read()
rc = 0
def check(cond, msg):
    global rc
    print(("  ok: " if cond else "  FAIL: ") + msg)
    if not cond: rc = 1
body = t.split("{% if mcp_portal_admin_api_host %}", 1)[1].split("{% endif %}", 1)
enabled, tail = body[0], body[1]
def block(header):
    i = enabled.index(header)
    j = enabled.index("\n}\n", i)
    return enabled[i:j]
get = block(r'location ~ ^/admin/api/(groups|users|me)$ {')
check("$request_method != GET" in get and "return 405" in get and "http_origin" not in get, "me/groups/users are GET-only, no Origin/CSRF demand")
req = block("location = /admin/api/requests {")
check('"^(GET|POST)$"' in req and "return 405" in req, "/requests answers 405 to anything but GET and POST")
m = re.search(r'if \(\$mcp_portal_gate !~ "(.*)"\) \{ return 403; \}', req)
check(m is not None and m.group(1) == r"^(GET\|.*|POST\|https://mcp\.metabolomics\.us\|1)$",
      "/requests lets GET through and POST only with the exact Origin and CSRF value")
check('set $mcp_portal_gate "$request_method|$http_origin|$http_x_mcp_csrf";' in req, "the gate string is method|Origin|CSRF")
check("client_max_body_size 8k;" in req, "/requests POST body is limited to 8k")
dec = block('location ~ "^/admin/api/requests/[0-9]{1,18}/decision$" {')
for line in ('if ($request_method != POST) { return 405; }',
             'if ($http_origin != "https://mcp.metabolomics.us") { return 403; }',
             'if ($http_x_mcp_csrf != "1") { return 403; }', "client_max_body_size 8k;"):
    check(line in dec, "decision: " + line)
chg = block("location ~ ^/admin/api/changes(/preview)?$ {")
check(all(l in dec for l in re.findall(r"^    (if .*|client_max_body_size .*)$", chg, re.M)),
      "decision has every guard the changes route has")
for name, b in (("me/groups/users", get), ("requests", req), ("decision", dec), ("changes", chg)):
    check("{{ upstream() }}" in b, f"{name} uses the shared upstream macro")
check(tail.strip().endswith("location /admin/api/ {\n    return 404;\n}"), "the catch-all 404 stays last and outside the opt-in")
sys.exit(rc)
PY

echo "portal-admin-api-catalog.inc.j2 (token-protected catalog; behaviour is proven in test-mcp-portal-nginx.sh)"
python3 - "$ROLE" <<'PY' || fail=1
import re, sys
role = sys.argv[1]
t = open(role + "/templates/portal-admin-api-catalog.inc.j2").read()
rc = 0
def check(cond, msg):
    global rc
    print(("  ok: " if cond else "  FAIL: ") + msg)
    if not cond: rc = 1
check("{% if mcp_portal_access_catalog_token | length > 0 %}" in t, "no route unless a token is configured")
check("location = /access-catalog.json {" in t and "limit_except GET { deny all; }" in t, "exact location, GET only")
check('if ($http_authorization != "Bearer {{ mcp_portal_access_catalog_token }}") { return 404; }' in t, "404 unless the exact bearer token")
check("auth_request" not in t and "proxy_pass" not in t, "no login needed, static file")
check('add_header Cache-Control "no-store" always;' in t and "nosniff" in t, "no-store and nosniff")
tasks = open(role + "/tasks/main.yml").read()
m = re.search(r"- name: MCP portal access catalog route.*?\n\n", tasks, re.S)
check(m is not None and 'mode: "0640"' in m.group(0) and "no_log: true" in m.group(0) and "owner: root" in m.group(0),
      "installed 0640 root with no_log")
check("^[A-Za-z0-9_-]{32,128}$" in tasks, "the token charset is validated")
d = open(role + "/defaults/main.yml").read()
check(re.search(r"^mcp_portal_access_catalog_token: .*default\(''\)", d, re.M) is not None, "the token defaults to empty (vault-sourced)")
sys.exit(rc)
PY

echo "mcp.conf header buffers (multi-KB oauth2-proxy session cookie)"
for d in "large_client_header_buffers 8 32k;" "proxy_buffer_size 16k;" "proxy_buffers 8 16k;" "proxy_busy_buffers_size 32k;"; do
  if grep -qF "$d" "$ROOT/ansible/roles/nginx/files/conf.d/mcp.conf"; then echo "  ok: $d"; else echo "  FAIL: missing $d"; fail=1; fi
done

echo "site.yml ordering"
python3 - "$ROOT/ansible/site.yml" <<'PY' || fail=1
import re, sys
t = open(sys.argv[1]).read()
o, a, b = t.find("role: oauth2_proxy"), t.find("role: mcp_portal"), t.find("role: nginx")
ok1 = 0 <= a < b
ok2 = 0 <= o < a
print(("  ok: " if ok1 else "  FAIL: ") + "mcp_portal runs before nginx")
print(("  ok: " if ok2 else "  FAIL: ") + "oauth2_proxy (installs the binary) runs before mcp_portal")
sys.exit(0 if ok1 and ok2 else 1)
PY
grep -q "OnUnitActiveSec={{ mcp_portal_status_interval }}" "$ROLE/tasks/main.yml" \
  && grep -q '^mcp_portal_status_interval: 60s' "$ROLE/defaults/main.yml" \
  && ok "timer runs every 60 s" || bad "timer interval is not 60 s"
for id in lcb flasheic masswiki denoise specdenoise cts-lite gcbinbase minix mona; do
  grep -q "id: $id," "$ROLE/defaults/main.yml" && ok "probe list has $id" || bad "probe list lacks $id"
done

echo "admin API proxy template (rendered with the real macro)"
python3 - "$ROLE/templates/portal-admin-api.inc.j2" <<'PY' || fail=1
import re, sys
from jinja2 import Environment
tpl = open(sys.argv[1]).read()
rc = 0
def check(cond, msg):
    global rc
    print(("  ok: " if cond else "  FAIL: ") + msg)
    if not cond: rc = 1
def render(host):
    return Environment().from_string(tpl).render(mcp_portal_admin_api_host=host, ansible_managed="x")
def blocks(text):
    out = {}
    for m in re.finditer(r"^location (= |~ )?(\S+) \{", text, re.M):
        depth, j = 1, m.end()
        while depth:
            depth += (text[j] == "{") - (text[j] == "}")
            j += 1
        out[((m.group(1) or "").strip() + " " + m.group(2)).strip()] = text[m.end():j - 1]
    return out
off = blocks(render(""))
check(set(off) == {"/admin/api/"} and "return 404" in off["/admin/api/"], "host unset: every /admin/api/ path is a 404, nothing proxied")
on = blocks(render("dev-api.metabolomics.us"))
check(not any("job-schedule" in k for k in on), "no job-schedule admin route is proxied")
check("/admin/api/job-schedule" not in render("dev-api.metabolomics.us"), "rendered include no longer mentions /admin/api/job-schedule")
check("~ ^/admin/api/(groups|users|me)$" in on and "~ ^/admin/api/changes(/preview)?$" in on, "groups/users/changes routes unchanged")
ea = on.get("= /admin/api/email-access", "")
eac = on.get("= /admin/api/email-access/changes", "")
ear = on.get("= /admin/api/email-access/resolve", "")
for name, b in (("email-access", ea), ("email-access/changes", eac), ("email-access/resolve", ear)):
    check(bool(b), f"{name} location exists (exact match, so nothing else falls into it)")
    check("auth_request /oauth2/auth;" in b, f"{name} is gated by oauth2-proxy")
    check("rewrite ^/admin/api/(.*)$ /settings/mcp-access/$1 break;" in b, f"{name} maps to /settings/mcp-access/{name}")
    check("proxy_hide_header Set-Cookie;" in b and "proxy_pass_request_headers off;" in b, f"{name} does not forward browser headers or return cookies")
check("$request_method != GET) { return 405; }" in ea and "$http_x_mcp_csrf" not in ea, "email-access is GET only and needs no CSRF header")
for name, b, limit in (("email-access/changes", eac, "64k"), ("email-access/resolve", ear, "8k")):
    check("$request_method != POST) { return 405; }" in b, f"{name} is POST only")
    check('$http_origin != "https://mcp.metabolomics.us") { return 403; }' in b and '$http_x_mcp_csrf != "1") { return 403; }' in b, f"{name} requires the portal Origin and X-MCP-CSRF")
    check(f"client_max_body_size {limit};" in b, f"{name} body limit is {limit}")
off_paths = set(off)
check("= /admin/api/email-access" not in off_paths and "return 404" in off.get("/admin/api/", ""), "host unset: email-access paths are 404 too")
U = r'"^/admin/api/users/[0-9]{1,18}/access\z"'
S1 = r'"^/admin/api/sets/[a-z0-9][a-z0-9_-]{0,62}\z"'
BD = r'"^/admin/api/requests/batch/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/decision\z"'
AD = r'"^/admin/api/account-requests/[0-9]{1,18}/decision\z"'
newroutes = {
    "~ " + U: (U, "GET", None, None, False),
    "= /admin/api/sets": ("= sets", "GET", None, None, False),
    "~ " + S1: ("sets/<name>", None, "16k", None, True),
    "= /admin/api/assignments": ("assignments", "POST", "16k", "35s", True),
    "~ " + BD: ("requests/batch/<uuid>/decision", "POST", "8k", "35s", True),
    "~ " + AD: ("account-requests/<id>/decision", "POST", "8k", "35s", True),
}
for key, (name, method, limit, timeout, mutating) in newroutes.items():
    b = on.get(key, "")
    check(bool(b), f"{name} location exists")
    check("auth_request /oauth2/auth;" in b and "rewrite ^/admin/api/(.*)$ /settings/mcp-access/$1 break;" in b, f"{name} is gated by oauth2-proxy and maps one-to-one")
    check("proxy_pass_request_headers off;" in b and "proxy_hide_header Set-Cookie;" in b, f"{name} does not forward browser headers or return cookies")
    if method:
        check(f"$request_method != {method}) {{ return 405; }}" in b, f"{name} is {method} only")
    check(("$http_x_mcp_csrf" in b) == mutating, f"{name} {'requires' if mutating else 'does not need'} the CSRF header")
    check(f"client_max_body_size {limit};" in b if limit else "client_max_body_size" not in b, f"{name} body limit {limit or 'unset'}")
    check(f"proxy_read_timeout {timeout};" in b if timeout else "proxy_read_timeout" not in b, f"{name} read timeout {timeout or 'unset'}")
sb = on.get("~ " + S1, "")
check('$request_method !~ "^(PUT|DELETE)$") { return 405; }' in sb, "sets/<name> is PUT and DELETE only")
check(r'$mcp_portal_gate !~ "^(PUT|DELETE)\|https://mcp\.metabolomics\.us\|1$") { return 403; }' in sb, "sets/<name> gate is anchored on method, Origin and CSRF")
ab = on.get("= /admin/api/assignments", "") + on.get("~ " + BD, "")
check(all('$http_origin != "https://mcp.metabolomics.us") { return 403; }' in x for x in (on["= /admin/api/assignments"], on["~ " + BD])), "assignments and batch decision require the portal Origin")
ar = on.get("= /admin/api/account-requests", "")
check(bool(ar), "account-requests location exists (exact match)")
check("auth_request /oauth2/auth;" in ar and "rewrite ^/admin/api/(.*)$ /settings/mcp-access/$1 break;" in ar, "account-requests is gated by oauth2-proxy and maps one-to-one")
check("proxy_pass_request_headers off;" in ar and "proxy_hide_header Set-Cookie;" in ar, "account-requests does not forward browser headers or return cookies")
check('$request_method !~ "^(GET|POST)$") { return 405; }' in ar, "account-requests is GET and POST only")
check(r'$mcp_portal_gate !~ "^(GET\|.*|POST\|https://mcp\.metabolomics\.us\|1)$") { return 403; }' in ar, "account-requests gate is the same folded gate as requests")
check("client_max_body_size 8k;" in ar and "proxy_read_timeout" not in ar, "account-requests body limit 8k, no read timeout")
check(on["= /admin/api/account-requests"].count("if (") == 2, "account-requests uses only the two returning ifs")
for k in ("~ " + U, "= /admin/api/sets", "~ " + S1, "= /admin/api/assignments", "~ " + BD, "= /admin/api/account-requests", "~ " + AD):
    check(k not in off, f"host unset: {k} is not proxied")
body_ifs = [m for b in on.values() for m in re.findall(r"if \([^)]*\) \{([^}]*)\}", b) if not m.strip().startswith("return")]
check(not body_ifs, "every `if` in the include only returns")
check(on.get("/admin/api/", "").strip() == "return 404;", "everything else under /admin/api/ stays a 404")
sys.exit(rc)
PY

echo "status generator (real HTTP on loopback)"
tmp="$(mktemp -d)"
pids=()
cleanup(){ for p in "${pids[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; rm -rf "$tmp"; }
trap cleanup EXIT

python3 - "$tmp" <<'PY' &
import json, sys, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == "/ok":
            code, body = 200, {"status": "ok", "version": "1.2.3", "checks": []}
        elif self.path == "/degraded":
            code, body = 200, {"status": "degraded", "version": "2.0.0", "checks": []}
        elif self.path == "/down":
            code, body = 503, {"status": "down", "version": "1.2.3", "checks": []}
        elif self.path == "/plain":
            code, body = 200, None
        else:
            code, body = 404, None
        raw = b"up" if body is None else json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(raw))); self.end_headers()
        self.wfile.write(raw)

s = HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1] + "/port", "w").write(str(s.server_address[1]))
s.serve_forever()
PY
pids+=($!)
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
port="$(cat "$tmp/port" 2>/dev/null)"
[ -n "$port" ] || { bad "fixture server did not start"; exit 1; }
# A port nothing listens on: bind then release.
dead="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"

cat > "$tmp/probes.json" <<EOF
[{"id":"a","url":"http://127.0.0.1:$port/ok"},
 {"id":"b","url":"http://127.0.0.1:$port/degraded"},
 {"id":"c","url":"http://127.0.0.1:$port/down"},
 {"id":"d","url":"http://127.0.0.1:$dead/healthz"},
 {"id":"e","url":"http://127.0.0.1:$port/plain"},
 {"id":"f","url":"http://127.0.0.1:$port/missing"}]
EOF
mkdir "$tmp/docroot"
echo '{"stale":true}' > "$tmp/docroot/status.json"
python3 "$GEN" --config "$tmp/probes.json" --out "$tmp/docroot/status.json" --timeout 2 \
  && ok "generator exits 0 when some servers are down" || bad "generator failed"

python3 - "$tmp/docroot/status.json" "$port" "$dead" <<'PY' || fail=1
import json, re, sys
raw = open(sys.argv[1]).read()
d = json.loads(raw)
rc = 0
def check(cond, msg):
    global rc
    print(("  ok: " if cond else "  FAIL: ") + msg)
    if not cond: rc = 1
iso = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
check(iso.match(d["generated_at"]) is not None, "generated_at is ISO 8601 UTC")
s = {x["id"]: x for x in d["servers"]}
check(list(s) == ["a", "b", "c", "d", "e", "f"], "servers keep config order")
check(s["a"]["ok"] and s["a"]["http_status"] == 200 and s["a"]["version"] == "1.2.3", "ok server: ok, 200, version")
check(isinstance(s["a"]["latency_ms"], int) and s["a"]["latency_ms"] >= 0, "latency_ms is a non-negative integer")
check(s["b"]["ok"] and s["b"]["version"] == "2.0.0", "degraded (200) counts as ok")
check(not s["c"]["ok"] and s["c"]["http_status"] == 503 and s["c"]["version"] == "1.2.3", "503 is down, version still read")
check(not s["d"]["ok"] and s["d"]["http_status"] is None and s["d"]["latency_ms"] is None and s["d"]["version"] is None,
      "connection refused: down, null status/latency/version")
check(s["e"]["ok"] and s["e"]["version"] is None, "non-JSON 200: ok, no version")
check(not s["f"]["ok"] and s["f"]["http_status"] == 404, "404 is down")
check(all(iso.match(x["checked_at"]) for x in d["servers"]), "every server has checked_at")
check("127.0.0.1" not in raw and sys.argv[2] not in raw and sys.argv[3] not in raw and "://" not in raw,
      "no probed URL, host or port is published")
sys.exit(rc)
PY
leftovers="$(find "$tmp/docroot" -mindepth 1 ! -name status.json)"
[ -z "$leftovers" ] && ok "no temp file left beside status.json" || bad "leftover files: $leftovers"
[ "$(stat -c %a "$tmp/docroot/status.json" 2>/dev/null || stat -f %Lp "$tmp/docroot/status.json")" = "644" ] \
  && ok "status.json is mode 0644 (nginx can read it)" || bad "status.json is not 0644"

echo '{"keep":"me"}' > "$tmp/docroot/status.json"
echo 'not json' > "$tmp/bad.json"
python3 "$GEN" --config "$tmp/bad.json" --out "$tmp/docroot/status.json" >/dev/null 2>&1 \
  && bad "generator accepted a broken config" || ok "broken config exits non-zero"
grep -q '"keep":"me"' "$tmp/docroot/status.json" \
  && ok "previous status.json survives a failed run" || bad "status.json was clobbered"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
