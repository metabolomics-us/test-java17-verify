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
                    "= /oauth2/auth", "= /oauth2/callback", "/oauth2/", "= /federation-catalog.json",
                    "= /federation/directory", *CONNECT},
      "no unexpected location blocks: " + ", ".join(sorted(locs)))
# Cognito login: ONLY the human portal pages are gated. Every backend/MCP route must
# stay ungated, or browser-less MCP clients (OAuth bearer tokens) get a login redirect.
for name in ("= /healthz", "= /nginx-healthz", "= /metrics", "= /mcp", "/mcp/", "/.well-known/",
             "= /mcp-write", "/mcp-write/", "= /.well-known/oauth-protected-resource/mcp-write",
             "= /404.html", "= /oauth2/auth", "= /oauth2/callback", "/oauth2/", "= /federation-catalog.json",
             "= /federation/directory", *CONNECT):
    check("auth_request" not in locs[name], f"{name} stays ungated (no auth_request)")
for name in CONNECT:
    check("proxy_pass" not in locs[name] and "try_files $uri =404;" in locs[name] and "limit_except GET { deny all; }" in locs[name],
          f"{name} is a public static GET-only file, never proxied")
check("proxy_pass" not in locs["= /federation-catalog.json"] and "try_files $uri =404;" in locs["= /federation-catalog.json"],
      "federation-catalog.json is a static file, never proxied")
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
# SSE: the MCP locations keep buffering off and the long read timeout.
for name in ("= /mcp", "/mcp/", "= /mcp-write", "/mcp-write/"):
    check("proxy_buffering off;" in locs[name] and "proxy_read_timeout    3600s;" in locs[name],
          f"{name} keeps streaming settings")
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
for name in ("= /admin/api/job-schedule", "= /admin/api/job-schedule/preview"):
    b = on.get(name, "")
    check(bool(b), f"{name} exists")
    check("rewrite ^/admin/api/(.*)$ /settings/mcp-access/$1 break;" in b, f"{name} maps to /settings/mcp-access/job-schedule[/preview]")
    check("auth_request /oauth2/auth;" in b, f"{name} is gated by oauth2-proxy")
    check("client_max_body_size 8k;" in b, f"{name} has a small body limit")
    check("https://mcp.metabolomics.us" in b and "$http_x_mcp_csrf" in b, f"{name} checks Origin and X-MCP-CSRF")
pre = on["= /admin/api/job-schedule/preview"]
check("$request_method != POST) { return 405; }" in pre, "preview is POST only")
js = on["= /admin/api/job-schedule"]
check("$request_method !~ ^(GET|POST)$) { return 405; }" in js, "job-schedule allows GET and POST only")
# Truth table of the flag-string idiom (P = POST, O = bad Origin, C = bad CSRF).
def denied(method, origin_ok, csrf_ok):
    flag = "P" if method == "POST" else ""
    if not origin_ok: flag += "O"
    if not csrf_ok: flag += "C"
    return re.search(r"^P.", flag) is not None
check("set $mcp_js_deny \"P\"" in js and "${mcp_js_deny}O" in js and "${mcp_js_deny}C" in js and "~ ^P.) { return 403; }" in js,
      "job-schedule POST guard uses the flag-string idiom")
check(not denied("GET", False, False), "GET needs no Origin or CSRF header")
check(not denied("POST", True, True), "POST with Origin and CSRF passes")
check(denied("POST", False, True) and denied("POST", True, False) and denied("POST", False, False), "POST missing Origin or CSRF is refused")
check("~ ^/admin/api/(groups|users)$" in on and "~ ^/admin/api/changes(/preview)?$" in on, "groups/users/changes routes unchanged")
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
