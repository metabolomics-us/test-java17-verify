#!/usr/bin/env bash
# test-woodpecker-server-capability.sh — tests for the forward-auth build check.
#
# Why this exists: `WOODPECKER_FORWARD_AUTH=true` in /etc/woodpecker/server.env
# on a stock upstream build is a SILENT NO-OP. The server starts cleanly, the
# flag is unknown to it, and everyone who reaches ci.metabolomics.us through
# Cognito then lands on Woodpecker's own GitHub login page -- which reads as
# "Cognito broke" while Cognito is doing its job. Upstream has no forward-auth
# flag at all (checked at v3.18.1 and v3.20.1: cmd/server/flags.go lists
# forge-oauth-client, session-expires, authenticate-public-repos, ... and no
# "forward"; and no WOODPECKER_FORWARD_* name appears in any *.go/*.md file of
# either tag), so only the fork build can honour it. The assertion is on the names,
# not on the word "forward", which occurs in unrelated code.
#
# The tool under test judges the build that will actually run, from
# `<server binary> --help`. Everything decided here is tested offline against
# captured help text; --run exercises the same classifier against a real
# executable, so the wiring is covered without a container runtime.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/ansible/roles/woodpecker/files/woodpecker-server-capability.sh"
fail=0
[ -f "$S" ] || { echo "FAIL: $S missing"; exit 1; }

# Help text as upstream v3.18.1 prints it (flag names from cmd/server/flags.go
# at that tag), with none of the forward-auth flags. The flag-name set is identical
# at v3.20.1 -- compared through the captured option fixtures in
# scripts/fixtures/ -- so this text stays representative of the pinned build.
STOCK_HELP='NAME:
   woodpecker-server - Woodpecker CI server

GLOBAL FLAGS:
   --help, -h  show help

OPTIONS:
   --server-addr value        http bind address (default: ":8000")
   --database-driver value    database backend (default: "sqlite3")
   --authenticate-public-repos
                              always use authentication to clone repositories even if they are public
   --session-expires value    session expiration time (default: "336h")
   --prometheus-auth-token value
                              prometheus endpoint authorization token
   --forge-oauth-client value
                              oauth2 client secret ID from the OAuth2 provider
   --forge-oauth-secret value oauth2 client secret
'
# The fork: the same build plus the three flags the runbook names through their
# env vars (WOODPECKER_FORWARD_AUTH, WOODPECKER_FORWARD_AUTH_HEADER,
# WOODPECKER_FORWARD_AUTH_FORGE_TOKEN).
FORK_HELP="$STOCK_HELP"'   --forward-auth     trust the auth-proxy identity header instead of the forge login
   --forward-auth-header value  request header carrying the authenticated email (default: "X-Auth-Request-Email")
   --forward-auth-forge-token value
                              shared forge token for forward-auth users
'
# Half-patched build: the switch exists, the shared token does not.
PARTIAL_HELP="$STOCK_HELP"'   --forward-auth     trust the auth-proxy identity header
   --forward-auth-header value  identity header name
'
# A help page that merely mentions the words in prose (a usage string, a deprecation
# note) must not be read as support, and neither must a longer flag stand in for a
# shorter one: --forward-auth-forge-token does not imply --forward-auth.
NEAR_MISS_HELP='   --forward-auth-forge-token-only value  a different flag entirely
   notes: "forward-auth was removed in favour of --forge-oauth-client"
'

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
printf '%s' "$STOCK_HELP"      > "$tmp/stock.txt"
printf '%s' "$FORK_HELP"       > "$tmp/fork.txt"
printf '%s' "$PARTIAL_HELP"    > "$tmp/partial.txt"
printf '%s' "$NEAR_MISS_HELP"  > "$tmp/nearmiss.txt"
: > "$tmp/empty.txt"

# A real executable to exercise --run: it prints the fork help and exits 0, the
# way the server binary does.
printf '%s' "$FORK_HELP" > "$tmp/fork-help.txt"
cat > "$tmp/fake-server" <<EOF
#!/usr/bin/env bash
cat "$tmp/fork-help.txt"
EOF
chmod +x "$tmp/fake-server"
printf '#!/usr/bin/env bash\nexit 7\n' > "$tmp/broken-server"; chmod +x "$tmp/broken-server"

check(){ # description want_rc want_substring file
  local desc="$1" want_rc="$2" want="$3" file="$4" got rc
  got="$("$S" --help-file "$file" 2>&1)"; rc=$?
  if [ "$rc" != "$want_rc" ] || { [ -n "$want" ] && ! printf '%s' "$got" | grep -q -- "$want"; }; then
    echo "  FAIL: $desc"; echo "    want rc=$want_rc containing [$want]"; echo "    got  rc=$rc out=[$got]"; fail=1
  else
    echo "  ok: $desc"
  fi
}

echo "woodpecker-server-capability.sh"

check "stock upstream build is not supported" 1 "^missing:" "$tmp/stock.txt"
check "  names every flag the stock build lacks" 1 "forward-auth" "$tmp/stock.txt"
check "fork build is supported" 0 "^supported:" "$tmp/fork.txt"
check "half-patched build is not supported" 1 "missing:" "$tmp/partial.txt"
check "  and reports only what is absent" 1 "forward-auth-forge-token" "$tmp/partial.txt"
check "a near-miss in prose is not support" 1 "missing:" "$tmp/nearmiss.txt"
check "  shorter flag is not satisfied by a longer one" 1 "forward-auth-header" "$tmp/nearmiss.txt"
check "empty help cannot be judged" 2 "^cannot-judge:" "$tmp/empty.txt"

# --require narrows what is asked for: a build judged on the switch alone.
got="$("$S" --require forward-auth --help-file "$tmp/partial.txt" 2>&1)"; rc=$?
[ "$rc" = 0 ] && printf '%s' "$got" | grep -q '^supported:' \
  && echo "  ok: --require narrows the list" \
  || { echo "  FAIL: --require narrows the list (rc=$rc out=[$got])"; fail=1; }

# --run wires the classifier to a real process.
got="$("$S" --run "$tmp/fake-server" 2>&1)"; rc=$?
[ "$rc" = 0 ] && printf '%s' "$got" | grep -q '^supported:' \
  && echo "  ok: --run judges a real executable" \
  || { echo "  FAIL: --run judges a real executable (rc=$rc out=[$got])"; fail=1; }

got="$("$S" --run "$tmp/broken-server" 2>&1)"; rc=$?
[ "$rc" = 2 ] && printf '%s' "$got" | grep -q '^cannot-judge:' \
  && echo "  ok: --run on a failing binary cannot be judged" \
  || { echo "  FAIL: --run on a failing binary (rc=$rc out=[$got])"; fail=1; }

# A prefix command (apptainer exec <sif> /bin/woodpecker-server) is how the role
# reaches the binary inside the pinned image.
got="$("$S" --run /usr/bin/env "$tmp/fake-server" 2>&1)"; rc=$?
[ "$rc" = 0 ] && echo "  ok: --run accepts a prefix command" \
  || { echo "  FAIL: --run accepts a prefix command (rc=$rc out=[$got])"; fail=1; }

exit $fail
