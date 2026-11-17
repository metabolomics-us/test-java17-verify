#!/usr/bin/env bash
# test-ci-vhost-identity-headers.sh — the vhost must never let a client choose
# the identity header that a forward-auth Woodpecker trusts.
#
# Why: `location /` authenticates with auth_request and then sets
# `X-Auth-Request-Email $email` from oauth2-proxy's answer. A Woodpecker built
# with forward-auth (docs/runbooks/woodpecker-forward-auth.md) treats that header
# as proof of who the caller is. But `/api/` has NO auth_request -- GitHub webhooks
# arrive with no session, so gating it would stop every build -- and nginx passes
# client request headers upstream as they arrive. So an anonymous request to
# `/api/user` carrying `X-Auth-Request-Email: someone@ucdavis.edu` reaches the
# server with a caller-chosen identity, and `/api/user/token` mints that user's
# API token. The clearing below is what makes the trust boundary real; without
# it, enabling forward-auth on this vhost turns Cognito-gated UI into
# unauthenticated impersonation of the API.
#
# nginx inheritance is why the check is per-location: a location that declares
# any proxy_set_header does NOT inherit the parent's proxy_set_header list, so a
# server-level "clear it" line protects nothing. Each location that reaches the
# CI server has to say it itself.
#
# Offline: parses the template as text, no nginx, no ansible, no host.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TPL="$ROOT/ansible/roles/woodpecker/templates/ci-vhost.j2"
fail=0
[ -f "$TPL" ] || { echo "FAIL: $TPL missing"; exit 1; }

# Split the template into location blocks and report, for each one that proxies
# to the CI server: its path, whether it authenticates, and which identity
# headers it sets or clears. Output: TAB-separated, one line per location.
#
# Locations that grpc_pass (/proto.*) are deliberately not in the report: the
# agent authenticates with gRPC metadata (WOODPECKER_AGENT_TOKEN), and the Go
# server does not read HTTP headers on that path, so there is no identity header
# to spoof there.
blocks() {
  awk '
    function note(line,   h, v, l) {
      # Comments describe the block, they are not directives: a line like
      # "# No auth_request here" must not be read as an auth_request.
      if (line ~ /^[ \t]*#/) return
      if (line ~ /auth_request[ 	]/) auth = "yes"
      if (line ~ /proxy_pass[ 	]+http:\/\/\{\{[ 	]*woodpecker_server_addr/) prox = "server"
      if (line ~ /grpc_pass[ 	]/) prox = "grpc"
      if (line ~ /proxy_set_header[ 	]+X-Auth-Request-/) {
        l = line
        sub(/^[ 	]*proxy_set_header[ 	]+/, "", l)
        h = l; sub(/[ 	].*$/, "", h)
        v = l; sub(/^[^ 	]+[ 	]+/, "", v)
        sub(/;[ 	]*$/, "", v)
        hdrs[h] = v
      }
    }
    function emit(   h) {
      if (prox == "server") {
        printf "%s\t%s\t", name, (auth ? "yes" : "no")
        for (h in hdrs) printf "%s=%s;", h, hdrs[h]
        print ""
      }
    }
    function braces(line,   masked, o, c) {
      # Jinja {{ ... }} is two braces each way and would be counted as a block;
      # mask it before counting, after note() has read the directives.
      masked = line
      gsub(/\{\{[^}]*\}\}/, "@", masked)
      o = gsub(/\{/, "{", masked); c = gsub(/\}/, "}", masked)
      return o - c
    }
    /^[ 	]*location[ 	]/ && depth == 0 {
      name = $0
      sub(/^[ 	]*location[ 	]+/, "", name)
      sub(/[ 	]*\{.*$/, "", name)
      auth = ""; prox = ""; delete hdrs
      note($0)
      depth = braces($0)
      if (depth <= 0) { emit(); depth = 0 }   # one-line block: { return 301 ...; }
      next
    }
    depth > 0 {
      note($0)
      depth += braces($0)
      if (depth <= 0) { emit(); depth = 0 }
    }
  ' "$TPL"
}

report="$(blocks)"; rc=$?
if [ "$rc" != 0 ]; then echo "FAIL: could not parse $TPL"; exit 1; fi
printf '%s\n' "$report" | sed 's/^/  block: /'

# The parser must have found the locations that matter, or the test proves
# nothing: a template restructured so the parser sees nothing would pass.
for want in "/api/" "/"; do
  printf '%s\n' "$report" | grep -q "^$want"$'\t' \
    || { echo "  FAIL: parser found no location $want reaching the CI server"; fail=1; }
done

while IFS=$'\t' read -r name auth headers; do
  [ -n "$name" ] || continue
  if [ "$auth" = "yes" ]; then
    # Authenticated location: the identity header must come from $email, which
    # nginx fills from oauth2-proxy's answer to the subrequest -- never from the
    # client.
    if printf '%s' "$headers" | grep -q "X-Auth-Request-Email=\$email;"; then
      echo "  ok: $name sets X-Auth-Request-Email from the proxy (\$email)"
    else
      echo "  FAIL: $name authenticates but does not set X-Auth-Request-Email=\$email (got: $headers)"
      fail=1
    fi
  else
    # Unauthenticated location (/api/, /proto.*): every header a forward-auth
    # build could read as identity must be cleared to "", so a caller cannot
    # supply one.
    bad=""
    for h in X-Auth-Request-Email X-Auth-Request-User X-Auth-Request-Groups X-Auth-Request-Preferred-Username; do
      printf '%s' "$headers" | grep -qF "$h=\"\";" || bad="$bad $h"
    done
    if [ -n "$bad" ]; then
      echo "  FAIL: $name has no auth_request and forwards a caller-chosen identity header:$bad"
      echo "        (proxy_set_header X-Auth-Request-<name> \"\"; for each -- nginx does not"
      echo "         inherit proxy_set_header into a location that declares its own)"
      fail=1
    else
      echo "  ok: $name clears the identity headers it cannot authenticate"
    fi
  fi
done <<< "$report"

exit $fail
