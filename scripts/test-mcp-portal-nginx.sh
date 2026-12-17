#!/usr/bin/env bash
# test-mcp-portal-nginx.sh — run the REAL mcp.conf + rendered portal-admin-api.inc in a
# throwaway nginx on loopback and prove what test-mcp-portal.sh can only read:
#   * the four access-request API routes forward to /settings/mcp-access/... with the
#     query string intact, behind the method / Origin / X-MCP-CSRF guards;
#   * a POST cannot get through without the guards, a GET is not subject to them;
#   * unknown /admin/api/ paths are 404, and the whole include is absent when disabled;
#   * /access-catalog.json: login-gated without a token configured; with one, bearer-only (404 otherwise), GET only;
#   * a signed-out deep link is handed to oauth2-proxy as the post-login destination,
#     and sign_out is not (it would loop).
# Needs nginx and a python3 with jinja2 (ansible's); WITHOUT them it says SKIP and exits 0,
# because the CI gate image has neither (see test-mcp-portal.sh). Local copies only:
# nothing under /etc/nginx is read or written, nothing is reloaded.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$ROOT/ansible/roles/nginx/files/conf.d/mcp.conf"
INC="$ROOT/ansible/roles/mcp_portal/templates/portal-admin-api.inc.j2"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

NGINX="$(command -v nginx || true)"
PY=""
ANSIBLE_PY="$(head -1 "$(command -v ansible 2>/dev/null || echo /nonexistent)" 2>/dev/null | sed -n 's/^#!//p')"
for c in python3 "$ANSIBLE_PY"; do
  if [ -n "$c" ] && command -v "$c" >/dev/null 2>&1 && "$c" -c 'import jinja2' 2>/dev/null; then PY="$c"; break; fi
done
if [ -z "$NGINX" ] || [ -z "$PY" ]; then
  echo "SKIP: needs nginx and a python3 with jinja2 (nginx='${NGINX:-none}' python='${PY:-none}')"
  exit 0
fi

tmp="$(mktemp -d)"
pids=()
cleanup(){ for p in "${pids[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; rm -rf "${tmp:?}"; }
trap cleanup EXIT
free_port(){ python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }
FAKE="$(free_port)"; WEB="$(free_port)"; OFF="$(free_port)"

# One fake backend for the things nginx talks to: the go-settings API (echoes what it
# received), oauth2-proxy (a session cookie "s=1" is signed in; sign_in/sign_out echo the
# redirect header they were handed) and the MCP gateway (/healthz).
cat > "$tmp/fake.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body, headers=()):
        raw = json.dumps(body).encode()
        self.send_response(code)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers(); self.wfile.write(raw)
    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        if self.path.startswith("/oauth2/auth"):
            if "s=1" in (self.headers.get("Cookie") or ""):
                return self.reply(202, {}, [("X-Auth-Request-Access-Token", "tok123")])
            return self.reply(401, {})
        if self.path.startswith("/oauth2/"):
            return self.reply(200, {"path": self.path, "redirect": self.headers.get("X-Auth-Request-Redirect")})
        return self.reply(200, {"method": self.command, "path": self.path, "host": self.headers.get("Host"),
                                "authorization": self.headers.get("Authorization"),
                                "idempotency": self.headers.get("Idempotency-Key"),
                                "cookie": self.headers.get("Cookie"), "body": body})
    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = handle_any
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 "$tmp/fake.py" "$FAKE" & pids+=($!)

# Render the include for the enabled and the disabled case.
render(){ "$PY" - "${2:-$INC}" "$1" "${3:-}" <<'PY'
import sys, jinja2
t = open(sys.argv[1]).read()
print(jinja2.Environment(undefined=jinja2.StrictUndefined, keep_trailing_newline=True)
      .from_string(t).render(ansible_managed="test", mcp_portal_admin_api_host=sys.argv[2],
                             mcp_portal_access_catalog_token=sys.argv[3]))
PY
}
CATINC="$ROOT/ansible/roles/mcp_portal/templates/portal-admin-api-catalog.inc.j2"
TOKEN="dummy-test-token_0123456789abcdefghijKLMN"   # test only, not a secret
mkdir -p "$tmp/mcp" "$tmp/mcp-off" "$tmp/docroot" "$tmp/logs"
render dev-api.metabolomics.us > "$tmp/mcp/portal-admin-api.inc.in" || { bad "template does not render"; exit 1; }
render "" > "$tmp/mcp-off/portal-admin-api.inc.in" || { bad "template does not render with the proxy disabled"; exit 1; }
# Local copies only: loopback upstream instead of the real API host, no system CA bundle.
for d in mcp mcp-off; do
  sed -e "s#proxy_pass https://dev-api.metabolomics.us;#proxy_pass http://127.0.0.1:$FAKE;#" \
      -e '/proxy_ssl_/d' "$tmp/$d/portal-admin-api.inc.in" > "$tmp/$d/portal-admin-api.inc"
done
render x "$CATINC" "$TOKEN" > "$tmp/mcp/portal-admin-api-catalog.inc" || { bad "catalog template does not render"; exit 1; }
render x "$CATINC" "" > "$tmp/mcp-off/portal-admin-api-catalog.inc" || { bad "catalog template does not render without a token"; exit 1; }
echo '<html>portal</html>' > "$tmp/docroot/index.html"
echo '{"version":1,"servers":[]}' > "$tmp/docroot/access-catalog.json"

# The real mcp.conf with its listen/TLS/paths adapted for loopback.
vhost(){  # $1 port, $2 include dir
  python3 - "$CONF" "$1" "$2" "$FAKE" "$tmp" <<'PY'
import re, sys
conf, port, incdir, fake, tmp = sys.argv[1:]
t = open(conf).read()
t = t.replace("include /etc/nginx/mcp/upstream.inc;", f"upstream mcp_backend {{ server 127.0.0.1:{fake}; }}")
head, rest = t.split("\nserver {", 1)                    # drop the port-80 server
rest = "server {" + rest.split("\nserver {", 1)[1]
rest = rest.replace("listen 443 ssl http2;", f"listen 127.0.0.1:{port};").replace("listen [::]:443 ssl http2;", "")
rest = re.sub(r"^\s*ssl_certificate(_key)?\s.*$", "", rest, flags=re.M)
rest = rest.replace("include conf.d/tls-common.inc;", "")
rest = rest.replace("include /etc/nginx/mcp/portal-admin-api*.inc;", f"include {incdir}/portal-admin-api*.inc;")
rest = rest.replace("root /srv/mcp-portal;", f"root {tmp}/docroot;")
rest = re.sub(r"(access_log|error_log)\s+/var/log/nginx/\S+;", "", rest)
rest = rest.replace("127.0.0.1:4183", f"127.0.0.1:{fake}")
rest = rest.replace("server_name mcp.metabolomics.us;", "server_name _;")
print(head + "\n" + rest)
PY
}
mkconf(){  # $1 name, $2 port, $3 include dir
  {
    echo "worker_processes 1; pid $tmp/$1.pid; error_log $tmp/logs/$1.log info;"
    echo "events { worker_connections 64; }"
    echo "http { access_log off; client_body_temp_path $tmp/b; proxy_temp_path $tmp/p; fastcgi_temp_path $tmp/f; uwsgi_temp_path $tmp/u; scgi_temp_path $tmp/s;"
    vhost "$2" "$3"
    echo "}"
  } > "$tmp/$1.conf"
}
mkconf on "$WEB" "$tmp/mcp"
mkconf off "$OFF" "$tmp/mcp-off"

echo "nginx syntax (real mcp.conf + rendered include, enabled)"
"$NGINX" -t -p "$tmp" -c "$tmp/on.conf" -e "$tmp/logs/on.log" >"$tmp/t.out" 2>&1 \
  && ok "nginx -t" || { bad "nginx -t: $(cat "$tmp/t.out")"; exit 1; }
"$NGINX" -p "$tmp" -c "$tmp/on.conf" -e "$tmp/logs/on.log" || { bad "nginx did not start"; exit 1; }
for _ in $(seq 50); do [ -s "$tmp/on.pid" ] && break; sleep 0.1; done
pids+=("$(cat "$tmp/on.pid")")

B="http://127.0.0.1:$WEB"; O="https://mcp.metabolomics.us"; S="Cookie: s=1"
code(){ curl -s -o /dev/null -w '%{http_code}' "$@"; }
field(){ python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1]))' "$1"; }
expect(){ [ "$2" = "$3" ] && ok "$1 -> $3" || bad "$1: got '$2', want '$3'"; }

echo "admin API: GET routes"
expect "GET /admin/api/me signed out is 401 (the page script handles it)" "$(code $B/admin/api/me)" 401
r="$(curl -s -H "$S" $B/admin/api/me)"
expect "GET me reaches /settings/mcp-access/me" "$(echo "$r" | field path)" /settings/mcp-access/me
expect "GET me sends the access token upstream" "$(echo "$r" | field authorization)" "Bearer tok123"
expect "GET me does not forward the browser cookie" "$(echo "$r" | field cookie)" None
r="$(curl -s -H "$S" "$B/admin/api/requests?batch=abc-123")"
expect "GET requests?batch=x keeps the query" "$(echo "$r" | field path)" "/settings/mcp-access/requests?batch=abc-123"
r="$(curl -s -H "$S" "$B/admin/api/requests?status=pending")"
expect "GET requests?status=pending keeps the query" "$(echo "$r" | field path)" "/settings/mcp-access/requests?status=pending"
expect "GET requests needs no Origin or CSRF header" "$(code -H "$S" $B/admin/api/requests)" 200
expect "GET groups still works" "$(code -H "$S" $B/admin/api/groups)" 200
expect "POST /admin/api/me" "$(code -X POST -H "$S" -H "Origin: $O" -H "X-MCP-CSRF: 1" $B/admin/api/me)" 405
expect "HEAD /admin/api/requests" "$(code -I -H "$S" $B/admin/api/requests)" 405
expect "DELETE /admin/api/requests" "$(code -X DELETE -H "$S" -H "Origin: $O" -H "X-MCP-CSRF: 1" $B/admin/api/requests)" 405

echo "admin API: POST /requests guards"
post(){ curl -s -o /dev/null -w '%{http_code}' -X POST -H "$S" -H 'Content-Type: application/json' -d '{}' "$@"; }
expect "POST requests, no Origin, no CSRF" "$(post $B/admin/api/requests)" 403
expect "POST requests, Origin only" "$(post -H "Origin: $O" $B/admin/api/requests)" 403
expect "POST requests, CSRF only" "$(post -H "X-MCP-CSRF: 1" $B/admin/api/requests)" 403
expect "POST requests, wrong Origin" "$(post -H "Origin: https://evil.example" -H "X-MCP-CSRF: 1" $B/admin/api/requests)" 403
expect "POST requests, Origin with a smuggled suffix" "$(post -H "Origin: $O|1" -H "X-MCP-CSRF: 1" $B/admin/api/requests)" 403
expect "POST requests, Origin extended to another host" "$(post -H "Origin: ${O}.evil.example" -H "X-MCP-CSRF: 1" $B/admin/api/requests)" 403
expect "POST requests, CSRF value 0" "$(post -H "Origin: $O" -H "X-MCP-CSRF: 0" $B/admin/api/requests)" 403
expect "POST requests, signed out but with both headers" "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Origin: $O" -H "X-MCP-CSRF: 1" $B/admin/api/requests)" 401
r="$(curl -s -X POST -H "$S" -H "Origin: $O" -H "X-MCP-CSRF: 1" -H 'Content-Type: application/json' -H 'Idempotency-Key: k-1' -d '{"reason":"x"}' $B/admin/api/requests)"
expect "POST requests with the guards reaches the API" "$(echo "$r" | field path)" /settings/mcp-access/requests
expect "  method preserved" "$(echo "$r" | field method)" POST
expect "  body preserved" "$(echo "$r" | field body)" '{"reason":"x"}'
expect "  Idempotency-Key forwarded" "$(echo "$r" | field idempotency)" k-1
big="$(python3 -c 'print("x"*9000)')"
expect "POST requests over 8k" "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "$S" -H "Origin: $O" -H "X-MCP-CSRF: 1" -d "$big" $B/admin/api/requests)" 413

echo "admin API: POST /requests/<id>/decision"
r="$(curl -s -X POST -H "$S" -H "Origin: $O" -H "X-MCP-CSRF: 1" -d '{}' $B/admin/api/requests/12/decision)"
expect "decision with the guards reaches the API" "$(echo "$r" | field path)" /settings/mcp-access/requests/12/decision
expect "decision, no headers" "$(post $B/admin/api/requests/12/decision)" 403
expect "decision, Origin only" "$(post -H "Origin: $O" $B/admin/api/requests/12/decision)" 403
expect "decision, CSRF only" "$(post -H "X-MCP-CSRF: 1" $B/admin/api/requests/12/decision)" 403
expect "GET decision" "$(code -H "$S" $B/admin/api/requests/12/decision)" 405
expect "decision with a non-numeric id" "$(post -H "Origin: $O" -H "X-MCP-CSRF: 1" $B/admin/api/requests/abc/decision)" 404
expect "decision with a traversal id" "$(post -H "Origin: $O" -H "X-MCP-CSRF: 1" "$B/admin/api/requests/12/../../x/decision")" 404

echo "admin API: users/<id>/access, sets, assignments, batch decision"
G=(-H "Origin: $O" -H "X-MCP-CSRF: 1")
UU=0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d
r="$(curl -s -H "$S" "$B/admin/api/users/42/access?x=1")"
expect "GET users/42/access reaches the API" "$(echo "$r" | field path)" "/settings/mcp-access/users/42/access?x=1"
expect "GET users/<18 digits>/access" "$(code -H "$S" $B/admin/api/users/123456789012345678/access)" 200
expect "GET users/<19 digits>/access" "$(code -H "$S" $B/admin/api/users/1234567890123456789/access)" 404
for p in users//access users/abc/access users/4a/access users/-1/access users/42/access/x users/42/acces users/42/access/ "users/42%0a/access"; do
  expect "GET $p" "$(code --path-as-is -H "$S" "$B/admin/api/$p")" 404
done
# nginx normalizes dot segments and doubled slashes BEFORE location matching, so these
# reach the upstream as the (valid) normalized path and nothing outside it.
expect "GET users/42/../1/access is normalized, not passed through" "$(curl -s --path-as-is -H "$S" "$B/admin/api/users/42/../1/access" | field path)" /settings/mcp-access/users/1/access
expect "GET users/42%2f..%2f1/access is normalized too" "$(curl -s --path-as-is -H "$S" "$B/admin/api/users/42%2f..%2f1/access" | field path)" /settings/mcp-access/users/1/access
expect "GET users/42/../../me/../groups reaches only the groups route" "$(curl -s --path-as-is -H "$S" "$B/admin/api/users/42/../../me/../groups" | field path)" /settings/mcp-access/groups
expect "POST users/42/access" "$(post "${G[@]}" $B/admin/api/users/42/access)" 405
expect "PUT users/42/access" "$(code -X PUT -H "$S" "${G[@]}" $B/admin/api/users/42/access)" 405
expect "GET users with the new query parameters" "$(curl -s -H "$S" "$B/admin/api/users?query=a%40b&group=g&cursor=c1&ids_only=1" | field path)" "/settings/mcp-access/users?query=a%40b&group=g&cursor=c1&ids_only=1"
expect "GET users/42 (no access segment)" "$(code -H "$S" $B/admin/api/users/42)" 404

expect "GET sets reaches the API" "$(curl -s -H "$S" $B/admin/api/sets | field path)" /settings/mcp-access/sets
expect "GET sets needs no Origin or CSRF header" "$(code -H "$S" $B/admin/api/sets)" 200
for m in POST PUT DELETE PATCH; do
  expect "$m sets" "$(code -X $m -H "$S" "${G[@]}" $B/admin/api/sets)" 405
done
expect "HEAD sets" "$(code -I -H "$S" $B/admin/api/sets)" 405
expect "GET sets/" "$(code -H "$S" $B/admin/api/sets/)" 404

r="$(curl -s -X PUT -H "$S" "${G[@]}" -H 'Content-Type: application/json' -d '{"a":1}' $B/admin/api/sets/lab-a_1)"
expect "PUT sets/<name> reaches the API" "$(echo "$r" | field path)" /settings/mcp-access/sets/lab-a_1
expect "  method preserved" "$(echo "$r" | field method)" PUT
expect "  body preserved" "$(echo "$r" | field body)" '{"a":1}'
r="$(curl -s -X DELETE -H "$S" "${G[@]}" "$B/admin/api/sets/lab-a_1?expected_version=7")"
expect "DELETE sets/<name> keeps expected_version" "$(echo "$r" | field path)" "/settings/mcp-access/sets/lab-a_1?expected_version=7"
expect "  method preserved" "$(echo "$r" | field method)" DELETE
for m in PUT DELETE; do
  mut(){ curl -s -o /dev/null -w '%{http_code}' -X $m -H "$S" -H 'Content-Type: application/json' -d '{}' "$@"; }
  expect "$m sets/x, no Origin, no CSRF" "$(mut $B/admin/api/sets/x)" 403
  expect "$m sets/x, Origin only" "$(mut -H "Origin: $O" $B/admin/api/sets/x)" 403
  expect "$m sets/x, CSRF only" "$(mut -H "X-MCP-CSRF: 1" $B/admin/api/sets/x)" 403
  expect "$m sets/x, wrong Origin" "$(mut -H "Origin: https://evil.example" -H "X-MCP-CSRF: 1" $B/admin/api/sets/x)" 403
  expect "$m sets/x, Origin with a smuggled suffix" "$(mut -H "Origin: $O|1" -H "X-MCP-CSRF: 1" $B/admin/api/sets/x)" 403
  expect "$m sets/x, CSRF value 0" "$(mut -H "Origin: $O" -H "X-MCP-CSRF: 0" $B/admin/api/sets/x)" 403
  expect "$m sets/x, signed out with both headers" "$(curl -s -o /dev/null -w '%{http_code}' -X $m "${G[@]}" $B/admin/api/sets/x)" 401
done
expect "GET sets/x" "$(code -H "$S" $B/admin/api/sets/x)" 405
expect "POST sets/x" "$(post "${G[@]}" $B/admin/api/sets/x)" 405
expect "PATCH sets/x" "$(code -X PATCH -H "$S" "${G[@]}" $B/admin/api/sets/x)" 405
expect "HEAD sets/x" "$(code -I -H "$S" $B/admin/api/sets/x)" 405
name63="$(python3 -c 'print("a"+"b"*62)')"
expect "PUT sets/<63 chars>" "$(code -X PUT -H "$S" "${G[@]}" -d '{}' "$B/admin/api/sets/$name63")" 200
expect "PUT sets/<64 chars>" "$(code -X PUT -H "$S" "${G[@]}" -d '{}' "$B/admin/api/sets/${name63}b")" 404
for p in sets/-x sets/_x sets/a.b sets/a%20b sets/a/b sets/a/ "sets/..%2fx" "sets/x%0a" "sets/%2e%2e"; do
  expect "PUT $p" "$(code --path-as-is -X PUT -H "$S" "${G[@]}" -d '{}' "$B/admin/api/$p")" 404
  expect "DELETE $p" "$(code --path-as-is -X DELETE -H "$S" "${G[@]}" "$B/admin/api/$p")" 404
done
expect "PUT sets//a is normalized to sets/a" "$(curl -s --path-as-is -X PUT -H "$S" "${G[@]}" -d '{}' "$B/admin/api/sets//a" | field path)" /settings/mcp-access/sets/a
expect "PUT sets/a/../b is normalized to sets/b" "$(curl -s --path-as-is -X PUT -H "$S" "${G[@]}" -d '{}' "$B/admin/api/sets/a/../b" | field path)" /settings/mcp-access/sets/b
# Upper case is rejected by the patterns, but nginx on a caseless filesystem (macOS)
# matches locations case-insensitively, so this only holds on Linux (production).
if [ "$(uname)" = Linux ]; then
  for p in sets/A sets/aB; do expect "PUT $p" "$(code -X PUT -H "$S" "${G[@]}" -d '{}' "$B/admin/api/$p")" 404; done
  expect "POST batch decision with an upper-case uuid" "$(code -X POST -H "$S" "${G[@]}" -d '{}' "$B/admin/api/requests/batch/${UU^^}/decision")" 404
else
  echo "  skip: upper-case name/uuid rejection (nginx on $(uname) matches locations caseless; run on Linux)"
fi
expect "PUT sets/x over 16k" "$(code -X PUT -H "$S" "${G[@]}" -d "$(python3 -c 'print("x"*17000)')" $B/admin/api/sets/x)" 413
expect "PUT sets/x just under 16k" "$(code -X PUT -H "$S" "${G[@]}" -d "$(python3 -c 'print("x"*16000)')" $B/admin/api/sets/x)" 200

r="$(curl -s -X POST -H "$S" "${G[@]}" -H 'Content-Type: application/json' -H 'Idempotency-Key: k-9' -d '{"u":[1]}' $B/admin/api/assignments)"
expect "POST assignments reaches the API" "$(echo "$r" | field path)" /settings/mcp-access/assignments
expect "  body preserved" "$(echo "$r" | field body)" '{"u":[1]}'
expect "  Idempotency-Key forwarded" "$(echo "$r" | field idempotency)" k-9
expect "POST assignments, no headers" "$(post $B/admin/api/assignments)" 403
expect "POST assignments, Origin only" "$(post -H "Origin: $O" $B/admin/api/assignments)" 403
expect "POST assignments, CSRF only" "$(post -H "X-MCP-CSRF: 1" $B/admin/api/assignments)" 403
expect "POST assignments, wrong Origin" "$(post -H "Origin: https://evil.example" -H "X-MCP-CSRF: 1" $B/admin/api/assignments)" 403
expect "POST assignments, signed out with both headers" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "${G[@]}" $B/admin/api/assignments)" 401
for m in GET PUT DELETE PATCH; do
  expect "$m assignments" "$(code -X $m -H "$S" "${G[@]}" $B/admin/api/assignments)" 405
done
expect "POST assignments/../me is normalized to the GET-only me route" "$(code --path-as-is -X POST -H "$S" "${G[@]}" -d '{}' "$B/admin/api/assignments/../me")" 405
expect "HEAD assignments" "$(code -I -H "$S" $B/admin/api/assignments)" 405
expect "POST assignments over 16k" "$(code -X POST -H "$S" "${G[@]}" -d "$(python3 -c 'print("x"*17000)')" $B/admin/api/assignments)" 413
for p in assignments/ assignments/x; do
  expect "POST $p" "$(code --path-as-is -X POST -H "$S" "${G[@]}" -d '{}' "$B/admin/api/$p")" 404
done

D="/admin/api/requests/batch/$UU/decision"
r="$(curl -s -X POST -H "$S" "${G[@]}" -d '{}' "$B$D")"
expect "POST batch decision reaches the API" "$(echo "$r" | field path)" "/settings/mcp-access/requests/batch/$UU/decision"
expect "batch decision, no headers" "$(post "$B$D")" 403
expect "batch decision, Origin only" "$(post -H "Origin: $O" "$B$D")" 403
expect "batch decision, CSRF only" "$(post -H "X-MCP-CSRF: 1" "$B$D")" 403
expect "batch decision, wrong Origin" "$(post -H "Origin: https://evil.example" -H "X-MCP-CSRF: 1" "$B$D")" 403
expect "batch decision, signed out with both headers" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "${G[@]}" "$B$D")" 401
for m in GET PUT DELETE PATCH; do
  expect "$m batch decision" "$(code -X $m -H "$S" "${G[@]}" "$B$D")" 405
done
expect "HEAD batch decision" "$(code -I -H "$S" "$B$D")" 405
expect "batch decision over 8k" "$(code -X POST -H "$S" "${G[@]}" -d "$big" "$B$D")" 413
for p in "requests/batch/${UU}0/decision" "requests/batch/${UU%?}/decision" "requests/batch/12/decision" \
         "requests/batch/abc/decision" "requests/batch/${UU//-/}/decision" "requests/batch/${UU/a1b2/g1b2}/decision" \
         "requests/batch/$UU/decision/x" "requests/batch/$UU" "requests/batch/$UU/" "requests/batch//decision" \
         "requests/batch/$UU%2f..%2fx/decision" "requests/batch/$UU%0a/decision" "requests/batch/x/$UU/decision"; do
  expect "POST $p" "$(code --path-as-is -X POST -H "$S" "${G[@]}" -d '{}' "$B/admin/api/$p")" 404
done

echo "admin API: account-requests"
expect "GET account-requests reaches the API" "$(curl -s -H "$S" $B/admin/api/account-requests | field path)" /settings/mcp-access/account-requests
expect "GET account-requests?status=all keeps the query" "$(curl -s -H "$S" "$B/admin/api/account-requests?status=all" | field path)" "/settings/mcp-access/account-requests?status=all"
expect "GET account-requests?status=decided keeps the query" "$(curl -s -H "$S" "$B/admin/api/account-requests?status=decided" | field path)" "/settings/mcp-access/account-requests?status=decided"
expect "GET account-requests needs no Origin or CSRF header" "$(code -H "$S" $B/admin/api/account-requests)" 200
expect "GET account-requests signed out" "$(code $B/admin/api/account-requests)" 401
r="$(curl -s -X POST -H "$S" "${G[@]}" -H 'Content-Type: application/json' -H 'Idempotency-Key: k-7' -d '{"note":"x"}' $B/admin/api/account-requests)"
expect "POST account-requests reaches the API" "$(echo "$r" | field path)" /settings/mcp-access/account-requests
expect "  method preserved" "$(echo "$r" | field method)" POST
expect "  body preserved" "$(echo "$r" | field body)" '{"note":"x"}'
expect "  Idempotency-Key forwarded" "$(echo "$r" | field idempotency)" k-7
expect "POST account-requests, no headers" "$(post $B/admin/api/account-requests)" 403
expect "POST account-requests, Origin only" "$(post -H "Origin: $O" $B/admin/api/account-requests)" 403
expect "POST account-requests, CSRF only" "$(post -H "X-MCP-CSRF: 1" $B/admin/api/account-requests)" 403
expect "POST account-requests, wrong Origin" "$(post -H "Origin: https://evil.example" -H "X-MCP-CSRF: 1" $B/admin/api/account-requests)" 403
expect "POST account-requests, Origin with a smuggled suffix" "$(post -H "Origin: $O|1" -H "X-MCP-CSRF: 1" $B/admin/api/account-requests)" 403
expect "POST account-requests, CSRF value 0" "$(post -H "Origin: $O" -H "X-MCP-CSRF: 0" $B/admin/api/account-requests)" 403
expect "POST account-requests, signed out with both headers" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "${G[@]}" $B/admin/api/account-requests)" 401
for m in PUT DELETE PATCH; do
  expect "$m account-requests" "$(code -X $m -H "$S" "${G[@]}" $B/admin/api/account-requests)" 405
done
expect "HEAD account-requests" "$(code -I -H "$S" $B/admin/api/account-requests)" 405
expect "POST account-requests over 8k" "$(code -X POST -H "$S" "${G[@]}" -d "$big" $B/admin/api/account-requests)" 413
expect "POST account-requests/ " "$(code --path-as-is -X POST -H "$S" "${G[@]}" -d '{}' "$B/admin/api/account-requests/")" 404

AD="/admin/api/account-requests/12/decision"
r="$(curl -s -X POST -H "$S" "${G[@]}" -d '{}' "$B$AD")"
expect "POST account-requests decision reaches the API" "$(echo "$r" | field path)" /settings/mcp-access/account-requests/12/decision
expect "account-requests decision, no headers" "$(post "$B$AD")" 403
expect "account-requests decision, Origin only" "$(post -H "Origin: $O" "$B$AD")" 403
expect "account-requests decision, CSRF only" "$(post -H "X-MCP-CSRF: 1" "$B$AD")" 403
expect "account-requests decision, wrong Origin" "$(post -H "Origin: https://evil.example" -H "X-MCP-CSRF: 1" "$B$AD")" 403
expect "account-requests decision, signed out with both headers" "$(curl -s -o /dev/null -w '%{http_code}' -X POST "${G[@]}" "$B$AD")" 401
for m in GET PUT DELETE PATCH; do
  expect "$m account-requests decision" "$(code -X $m -H "$S" "${G[@]}" "$B$AD")" 405
done
expect "HEAD account-requests decision" "$(code -I -H "$S" "$B$AD")" 405
expect "account-requests decision over 8k" "$(code -X POST -H "$S" "${G[@]}" -d "$big" "$B$AD")" 413
expect "account-requests decision, 18-digit id" "$(code -X POST -H "$S" "${G[@]}" -d '{}' "$B/admin/api/account-requests/123456789012345678/decision")" 200
for p in account-requests/1234567890123456789/decision account-requests/abc/decision account-requests//decision \
         account-requests/12/decision/x account-requests/12 account-requests/12/ account-requests/12%0a/decision \
         "account-requests/12/decision%0a" "account-requests/12%2f..%2fx/decision" "account-requests/12/../../x/decision" \
         account-requests/-1/decision account-requests/1.5/decision; do
  expect "POST $p" "$(code --path-as-is -X POST -H "$S" "${G[@]}" -d '{}' "$B/admin/api/$p")" 404
done

echo "admin API: removed job-schedule routes are 404"
for p in /admin/api/job-schedule /admin/api/job-schedule/preview; do
  expect "GET $p" "$(code -H "$S" "$B$p")" 404
done

echo "MCP write endpoint (main's own): proxied to the backend, never to the static root"
for p in /mcp-write /mcp-write/x /.well-known/oauth-protected-resource/mcp-write; do
  expect "GET $p reaches the backend ungated" "$(curl -s "$B$p" | field path)" "$p"
done

echo "admin API: everything else is 404"
for p in /admin/api/ /admin/api/nope /admin/api/requests/ /admin/api/requests/12 /admin/api/requests/12/decision/x /admin/api/changes/x /admin/api/me/x; do
  expect "GET $p" "$(code -H "$S" "$B$p")" 404
done
expect "POST changes still passes" "$(post -H "Origin: $O" -H "X-MCP-CSRF: 1" $B/admin/api/changes)" 200
expect "POST changes still guarded" "$(post $B/admin/api/changes)" 403

echo "access-catalog.json (token-protected; token set on this instance)"
AUTHZ="Authorization: Bearer $TOKEN"
expect "no credentials" "$(code $B/access-catalog.json)" 404
expect "a portal session alone does not open it" "$(code -H "$S" $B/access-catalog.json)" 404
expect "wrong token" "$(code -H "Authorization: Bearer ${TOKEN}x" $B/access-catalog.json)" 404
expect "token prefix" "$(code -H "Authorization: Bearer ${TOKEN%?}" $B/access-catalog.json)" 404
expect "token without the Bearer scheme" "$(code -H "Authorization: $TOKEN" $B/access-catalog.json)" 404
expect "right token, no session" "$(code -H "$AUTHZ" $B/access-catalog.json)" 200
expect "  body" "$(curl -s -H "$AUTHZ" $B/access-catalog.json | field version)" 1
expect "  content type" "$(curl -s -o /dev/null -w '%{content_type}' -H "$AUTHZ" $B/access-catalog.json)" application/json
expect "  cache header" "$(curl -sI -H "$AUTHZ" $B/access-catalog.json | tr -d '\r' | grep -i '^cache-control' | cut -d' ' -f2-)" no-store
expect "POST with the right token" "$(code -X POST -d x -H "$AUTHZ" $B/access-catalog.json)" 403
expect "POST without a token" "$(code -X POST -d x $B/access-catalog.json)" 403
if grep -q "$TOKEN" "$tmp/logs/on.log" 2>/dev/null; then bad "the token appears in the nginx error log"; else ok "the token is not in the nginx error log"; fi
expect "the portal itself still needs a session (answered by oauth2 sign_in)" "$(curl -s $B/ | field path)" /oauth2/sign_in
expect "MCP /healthz is still ungated" "$(code $B/healthz)" 200

echo "sign-in redirect"
# The unauthenticated request is answered by the sign-in page, which the fake oauth2-proxy
# renders as JSON echoing the X-Auth-Request-Redirect header nginx handed it.
r="$(curl -s "$B/admin/requests/?batch=11111111-2222-3333-4444-555555555555")"
expect "deep link: signed-out request is answered by oauth2 sign_in" "$(echo "$r" | field path)" /oauth2/sign_in
expect "deep link: destination is the requested URL" "$(echo "$r" | field redirect)" "/admin/requests/?batch=11111111-2222-3333-4444-555555555555"
expect "plain / gives /" "$(curl -s $B/ | field redirect)" "/"
expect "status.json gives its own path" "$(curl -s $B/status.json | field redirect)" "/status.json"
expect "encoded query survives byte for byte" "$(curl -s "$B/admin/requests/?batch=a%26b&x=1" | field redirect)" "/admin/requests/?batch=a%26b&x=1"
expect "direct /oauth2/sign_in sends no destination" "$(curl -s $B/oauth2/sign_in | field redirect)" None
expect "direct /oauth2/sign_in?rd= is left to oauth2-proxy" "$(curl -s "$B/oauth2/sign_in?rd=/x" | field path)" "/oauth2/sign_in?rd=/x"
expect "sign_out sends no destination (would loop)" "$(curl -s $B/oauth2/sign_out | field redirect)" None
# Always a same-origin path, never a URL built from a client-controlled host.
r="$(curl -s -H 'Host: evil.example' -H 'X-Forwarded-Host: evil.example' "$B/admin/requests/")"
expect "a hostile Host header cannot change the destination" "$(echo "$r" | field redirect)" "/admin/requests/"
r="$(curl -s --path-as-is "$B//evil.example/x")"
expect "a // path is passed as sent (oauth2-proxy then refuses it and uses /)" "$(echo "$r" | field redirect)" "//evil.example/x"

echo "disabled proxy (mcp_portal_admin_api_host empty): only the catch-all remains"
"$NGINX" -t -p "$tmp" -c "$tmp/off.conf" -e "$tmp/logs/off.log" >"$tmp/t2.out" 2>&1 \
  && ok "nginx -t (disabled)" || bad "nginx -t (disabled): $(cat "$tmp/t2.out")"
if "$NGINX" -p "$tmp" -c "$tmp/off.conf" -e "$tmp/logs/off.log"; then
  for _ in $(seq 50); do [ -s "$tmp/off.pid" ] && break; sleep 0.1; done
  pids+=("$(cat "$tmp/off.pid")")
  for p in /admin/api/me /admin/api/requests /admin/api/groups; do
    expect "GET $p with the proxy disabled" "$(code -H "$S" "http://127.0.0.1:$OFF$p")" 404
  done
  expect "access-catalog.json, token unset, no credentials (login-gated)" "$(curl -s "http://127.0.0.1:$OFF/access-catalog.json" | field path)" /oauth2/sign_in
  expect "access-catalog.json, token unset, any bearer (login-gated)" "$(curl -s -H "$AUTHZ" "http://127.0.0.1:$OFF/access-catalog.json" | field path)" /oauth2/sign_in
  expect "access-catalog.json, token unset, with a session" "$(code -H "$S" "http://127.0.0.1:$OFF/access-catalog.json")" 200
  for p in /admin/api/sets /admin/api/sets/x /admin/api/assignments /admin/api/account-requests /admin/api/account-requests/12/decision /admin/api/users/42/access "/admin/api/requests/batch/$UU/decision"; do
    expect "POST $p with the proxy disabled" "$(post -H "Origin: $O" -H "X-MCP-CSRF: 1" "http://127.0.0.1:$OFF$p")" 404
  done
  expect "POST requests with the proxy disabled" "$(post -H "Origin: $O" -H "X-MCP-CSRF: 1" "http://127.0.0.1:$OFF/admin/api/requests")" 404
else
  bad "nginx (disabled) did not start"
fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
