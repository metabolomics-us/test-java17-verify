#!/usr/bin/env bash
# test-denoise-mcp-probe.sh — unit tests for the Denoise MCP monitoring probe.
#
# The probe has three pure modes (--parse, --evaluate, --render) and one live
# mode (--probe) that only wires them to HTTP. Everything with decision logic is
# tested offline here: canned MCP replies in, verdicts and node_exporter textfile
# metrics out. No endpoint, no network.
#
# Why these verdicts exist: the MCP process has no /health route -- a GET on the
# endpoint 404s, and a GET with the right Accept header opens an SSE stream that
# never closes. The only request that answers is a POST, and the two that matter
# are tools/list (is the server serving its tools) and tools/call service_info
# (is it the build we think it is). See roles/nginx/files/conf.d/denoise-mcp.conf
# and impossible-mass-denoise ops/deploy/README.md.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
P="$ROOT/ansible/roles/monitoring/files/denoise-mcp-probe.py"
fail=0
[ -f "$P" ] || { echo "FAIL: $P missing"; exit 1; }

run(){ python3 "$P" "$@"; }   # args

expect(){ # description expected-exit expected-output args...
  local desc="$1" want_rc="$2" want="$3"; shift 3
  local got rc
  got="$(run "$@" 2>&1)"; rc=$?
  if [ "$rc" != "$want_rc" ] || [ "$got" != "$want" ]; then
    echo "  FAIL: $desc"; echo "    want rc=$want_rc out=[$want]"; echo "    got  rc=$rc out=[$got]"; fail=1
  else
    echo "  ok: $desc"
  fi
}

expect_lines(){ # description expected-exit expected-lines-newline-separated args...
  local desc="$1" want_rc="$2" want="$3"; shift 3
  local got rc
  got="$(run "$@" 2>&1 | sort | tr '\n' '|' | sed 's/|$//')"; rc=${PIPESTATUS[0]}
  if [ "$rc" != "$want_rc" ] || [ "$got" != "$want" ]; then
    echo "  FAIL: $desc"; echo "    want rc=$want_rc [$want]"; echo "    got  rc=$rc [$got]"; fail=1
  else
    echo "  ok: $desc"
  fi
}

TOOLS_OK='{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"clean_spectrum"},{"name":"clean_batch"},{"name":"explain_ion"},{"name":"service_info"}]}}'
TOOLS_CANON='{"id":1,"jsonrpc":"2.0","result":{"tools":[{"name":"clean_spectrum"},{"name":"clean_batch"},{"name":"explain_ion"},{"name":"service_info"}]}}'
SVC_OK='{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"fingerprint":"5aae4ec26694da4d","version":"1.4.0"}}}'

expect_rc(){ # description expected-exit args...   (stderr text is not asserted)
  local desc="$1" want_rc="$2"; shift 2
  run "$@" >/dev/null 2>&1; local rc=$?
  [ "$rc" = "$want_rc" ] && echo "  ok: $desc" \
    || { echo "  FAIL: $desc want rc=$want_rc got rc=$rc"; fail=1; }
}

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
printf '%s' "$TOOLS_OK" > "$tmp/tools.json"
printf '%s' "$SVC_OK"   > "$tmp/svc.json"
printf '%s' "$TOOLS_OK" > "$tmp/plain.json"

# ---- --parse: an MCP reply is either plain JSON or an SSE frame --------------
parse(){ # description expected args...
  local desc="$1" want="$2"; shift 2
  local got; got="$(run --parse-file "$@" 2>&1)"
  [ "$got" = "$want" ] && echo "  ok: $desc" || { echo "  FAIL: $desc want [$want] got [$got]"; fail=1; }
}
parse "plain JSON body"          "$TOOLS_CANON" "$tmp/plain.json"
printf 'event: message\n\ndata: %s\n\n' "$TOOLS_OK" > "$tmp/sse.json"
parse "single SSE frame"         "$TOOLS_CANON" "$tmp/sse.json"
printf 'event: endpoint\ndata: /mcp/?session=abc\n\nevent: message\ndata: %s\n\n' "$TOOLS_OK" > "$tmp/sse2.json"
parse "SSE: the session frame is skipped, the message frame wins" "$TOOLS_CANON" "$tmp/sse2.json"
printf 'data: %s\n' "$TOOLS_OK" > "$tmp/sse3.json"
parse "SSE frame without an event: line" "$TOOLS_CANON" "$tmp/sse3.json"
printf 'not json at all\n' > "$tmp/junk.json"
expect_rc "parse: unparseable body is an error" 4 --parse-file "$tmp/junk.json"
printf 'data: {broken\n\nevent: message\n' > "$tmp/bad.json"
expect_rc "parse: SSE frame with broken JSON is an error" 4 --parse-file "$tmp/bad.json"

# ---- --evaluate: what makes an endpoint healthy ------------------------------
ev(){ # description expected-exit expected-lines(sorted, |-joined) extra-args
  local desc="$1" want_rc="$2" want="$3"; shift 3
  local got rc
  got="$(run --evaluate --tools-list "$tmp/tools.json" --service-info "$tmp/svc.json" "$@" 2>&1 \
        | sort | tr '\n' '|' | sed 's/|$//')"; rc=${PIPESTATUS[0]}
  if [ "$rc" != "$want_rc" ] || [ "$got" != "$want" ]; then
    echo "  FAIL: $desc"; echo "    want rc=$want_rc [$want]"; echo "    got  rc=$rc  [$got]"; fail=1
  else
    echo "  ok: $desc"
  fi
}
ev "everything as expected, fingerprint pinned and matching" 0 "fingerprint:5aae4ec26694da4d|ok" \
  --expect-tool clean_spectrum --expect-tool clean_batch --expect-tool explain_ion \
  --expect-tool service_info --expect-fingerprint 5aae4ec26694da4d
ev "no fingerprint pin: the observed value is reported the same way" 0 "fingerprint:5aae4ec26694da4d|ok"
printf '%s' '{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"clean_spectrum"},{"name":"clean_batch"},{"name":"service_info"}]}}' > "$tmp/three.json"
ev "a tool the endpoint stopped serving" 1 "fingerprint:5aae4ec26694da4d|missing_tool:explain_ion" \
  --tools-list "$tmp/three.json" \
  --expect-tool clean_spectrum --expect-tool clean_batch --expect-tool explain_ion
printf '%s' '{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}' > "$tmp/err.json"
ev "JSON-RPC error on tools/list" 1 "fingerprint:5aae4ec26694da4d|jsonrpc_error:-32601" \
  --tools-list "$tmp/err.json"
printf '%s' '{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"version":"1.4.0"}}}' > "$tmp/nofp.json"
ev "service_info with no fingerprint" 1 "bad_service_info|ok" --service-info "$tmp/nofp.json"
printf '%s' '{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"data":{"fingerprint":"5aae4ec26694da4d"},"provenance":{},"page":{},"partial":{"missing":[]},"truncated":false}}}' > "$tmp/envelope.json"
ev "contract envelope: fingerprint under structuredContent.data (post-#48 shape)" 0 "fingerprint:5aae4ec26694da4d|ok" \
  --service-info "$tmp/envelope.json" --expect-fingerprint 5aae4ec26694da4d
printf '%s' '{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"data":{"version":"1.1.0"},"truncated":false}}}' > "$tmp/envelope-nofp.json"
ev "contract envelope without a fingerprint" 1 "bad_service_info|ok" --service-info "$tmp/envelope-nofp.json"
printf '%s' '{"jsonrpc":"2.0","id":1,"result":{"tools":"nope"}}' > "$tmp/notlist.json"
ev "tools/list whose result is not a list" 1 "bad_tools_list|fingerprint:5aae4ec26694da4d" \
  --tools-list "$tmp/notlist.json"
printf '%s' '{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"clean_spectrum"},{"name":"clean_batch"},{"name":"explain_ion"},{"name":"service_info"},{"name":"new_tool"}]}}' > "$tmp/extra.json"
ev "an extra tool the pin does not list is still healthy" 0 "fingerprint:5aae4ec26694da4d|ok" \
  --expect-tool clean_spectrum --expect-tool clean_batch --expect-tool explain_ion \
  --expect-tool service_info --expect-fingerprint 5aae4ec26694da4d --tools-list "$tmp/extra.json"
printf '%s' '{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"fingerprint":"ffffffffffffffff","version":"1.4.1"}}}' > "$tmp/diff.json"
ev "a different build than the pin" 1 "fingerprint:ffffffffffffffff|fingerprint_mismatch:ffffffffffffffff|ok" \
  --expect-fingerprint 5aae4ec26694da4d --service-info "$tmp/diff.json"

# ---- --render: verdicts become node_exporter textfile metrics ----------------
render(){ # description expected-exit expected-substrings(| separated) extra-args
  local desc="$1" want_rc="$2" needles="$3"; shift 3
  local got rc; got="$(run --render --tools-count 4 --duration 0.05 "$@" 2>&1)"; rc=$?
  local missing="" IFS='|'
  for n in $needles; do grep -qF -- "$n" <<<"$got" || missing="$missing $n"; done
  unset IFS
  if [ "$rc" != "$want_rc" ] || [ -n "$missing" ]; then
    echo "  FAIL: $desc (rc=$rc missing:$missing)"; echo "    got: $(tr '\n' ';' <<<"$got")"; fail=1
  else
    echo "  ok: $desc"
  fi
}
echo "ok" | render "healthy: up, tools, service_info up" 0 \
  "denoise_mcp_up 1|denoise_mcp_service_info_up 1|denoise_mcp_tools 4|denoise_mcp_probe_duration_seconds 0.05"
echo "fingerprint:5aae4ec26694da4d" | render "observed fingerprint carries its own metric" 0 \
  "denoise_mcp_up 1|denoise_mcp_fingerprint{fingerprint=\"5aae4ec26694da4d\"} 1"
echo "fingerprint_mismatch:ffffffffffffffff" | render "wrong build: matches=0, still up, observed value still published" 0 \
  "denoise_mcp_fingerprint_matches 0|denoise_mcp_fingerprint{fingerprint=\"ffffffffffffffff\"} 1|denoise_mcp_up 1"
echo "missing_tool:explain_ion" | render "missing tool: not up" 0 "denoise_mcp_up 0"
echo "jsonrpc_error:-32601" | render "jsonrpc error: nothing is up" 0 \
  "denoise_mcp_up 0|denoise_mcp_service_info_up 0"
echo "unreachable" | render "the endpoint did not answer at all" 0 \
  "denoise_mcp_up 0|denoise_mcp_service_info_up 0" --tools-count 0
printf 'ok\nfingerprint:5aae4ec26694da4d\n' | render "textfile output is valid exposition format" 0 \
  "# HELP denoise_mcp_up|# TYPE denoise_mcp_up gauge"
# A verdict line nothing recognises must not silently render as healthy.
echo "wat" | render "unrecognised verdict is an error" 2 "unrecognised verdict"

# --prom writes atomically: a half-written metrics file would make Prometheus
# scrape a truncated (therefore wrong) sample set.
printf 'ok\n' > "$tmp/verdicts.txt"
out="$tmp/metrics.prom"
run --render --tools-count 4 --duration 0.01 --verdicts "$tmp/verdicts.txt" --prom "$out" >/dev/null 2>&1
if [ -s "$out" ] && grep -q 'denoise_mcp_up 1' "$out"; then
  echo "  ok: render --prom writes the file"
else
  echo "  FAIL: render --prom did not write usable metrics ($(ls -l "$out" 2>&1))"; fail=1
fi
left=$(find "$tmp" -maxdepth 1 -name '*.tmp' | wc -l)
[ "$left" -eq 0 ] && echo "  ok: render --prom leaves no temp file behind" \
  || { echo "  FAIL: $left temp file(s) left in $tmp"; fail=1; }

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
