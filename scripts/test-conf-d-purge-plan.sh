#!/usr/bin/env bash
# test-conf-d-purge-plan.sh — unit tests for the conf.d purge planner.
#
# Why this exists: `nginx_conf_d_purge: true` deletes every live file in
# /etc/nginx/conf.d whose name the role does not ship. On 2026-11-08 the head's
# converge tree (/root/cluster) was found to predate conf.d/denoise-mcp.conf by
# 39 files, so the next converge from it would have deleted the live
# denoise.mcp.metabolomics.us vhost and reloaded nginx. Deleting a vhost nobody
# shipped is exactly what purge is for, so the guard has to be a decision this
# file can prove, not a comment in defaults/main.yml.
#
# Offline by design: canned lists in, decisions out. No nginx, no host.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
P="$ROOT/ansible/roles/nginx/files/conf-d-purge-plan.py"
fail=0

check(){ # description expected-exit expected-lines... -- args
  local desc="$1" want_rc="$2"; shift 2
  local want_lines=() args=() seen_sep=0
  for a in "$@"; do
    if [ "$seen_sep" = 0 ] && [ "$a" = "--" ]; then seen_sep=1; continue; fi
    if [ "$seen_sep" = 0 ]; then want_lines+=("$a"); else args+=("$a"); fi
  done
  local want
  want="$(printf '%s\n' "${want_lines[@]:-}" | grep -v '^$' | sort)"
  local out rc
  out="$(python3 "$P" "${args[@]}" 2>/dev/null)"; rc=$?
  local got; got="$(printf '%s\n' "$out" | grep -E '^(keep|purge|refuse) ' | sort)"
  if [ "$rc" != "$want_rc" ]; then
    echo "  FAIL: $desc exit $rc (want $want_rc)"; fail=1
  elif [ "$got" != "$want" ]; then
    echo "  FAIL: $desc"; echo "    want: $want" | sed 's/^/    /'; echo "    got:  $got" | sed 's/^/    /'
    fail=1
  else
    echo "  ok: $desc"
  fi
}

check_stderr(){ # description needle -- args
  local desc="$1" needle="$2"; shift 2
  local args=() seen_sep=0
  for a in "$@"; do
    if [ "$seen_sep" = 0 ] && [ "$a" = "--" ]; then seen_sep=1; continue; fi
    [ "$seen_sep" = 1 ] && args+=("$a")
  done
  # Capture first, then grep: `grep -q` closes the pipe on the first match, and under
  # `set -o pipefail` the resulting SIGPIPE would make a correct run look like a failure.
  local err
  err="$(python3 "$P" "${args[@]}" 2>&1 >/dev/null || true)"
  if grep -q "$needle" <<<"$err"; then
    echo "  ok: $desc"
  else
    echo "  FAIL: $desc (stderr did not mention: $needle)"; fail=1
  fi
}

[ -f "$P" ] || { echo "FAIL: $P missing"; exit 1; }

# A vhost the role ships is never touched.
check "managed vhost is kept" 0 \
  keep\ /etc/nginx/conf.d/denoise-mcp.conf \
  -- --managed denoise-mcp.conf --live /etc/nginx/conf.d/denoise-mcp.conf

# The head-tree hazard: a live vhost the converge tree does not ship.
check "unmanaged vhost is refused, not deleted" 3 \
  keep\ /etc/nginx/conf.d/denoise-mcp.conf \
  refuse\ /etc/nginx/conf.d/other-role.conf \
  -- --managed denoise-mcp.conf --live /etc/nginx/conf.d/denoise-mcp.conf \
     --live /etc/nginx/conf.d/other-role.conf

# ...and the operator's escape hatch: name it, and it goes.
check "declared unmanaged file is purged" 0 \
  purge\ /etc/nginx/conf.d/other-role.conf \
  keep\ /etc/nginx/conf.d/denoise-mcp.conf \
  -- --managed denoise-mcp.conf --allow other-role.conf \
     --live /etc/nginx/conf.d/denoise-mcp.conf --live /etc/nginx/conf.d/other-role.conf

# nginx only loads *.conf, and the role's find also collects *.inc (private
# includes are kept out of conf.d entirely). Anything else is not a vhost.
check "non-vhost junk is left alone" 0 \
  keep\ /etc/nginx/conf.d/mcp.conf.3321340.2026-10-22@15:33:30~ \
  keep\ /etc/nginx/conf.d/README.md \
  -- --managed denoise-mcp.conf --live /etc/nginx/conf.d/mcp.conf.3321340.2026-10-22@15:33:30~ \
     --live /etc/nginx/conf.d/README.md

# A private include that wandered into conf.d is a config change, not junk.
check "unmanaged .inc is refused" 3 \
  refuse\ /etc/nginx/conf.d/leak.inc \
  -- --managed denoise-mcp.conf --live /etc/nginx/conf.d/leak.inc

# The role shipping a file the box does not have yet is an add, not a delete.
check "role-only file produces no removal" 0 \
  keep\ /etc/nginx/conf.d/denoise-mcp.conf \
  -- --managed denoise-mcp.conf --managed new-site.conf --live /etc/nginx/conf.d/denoise-mcp.conf

# Nothing live, nothing to decide.
check "empty live set is quiet" 0 -- --managed denoise-mcp.conf

# --managed-dir reads the role's files/conf.d, which is what the task passes.
tmp="$(mktemp -d)"; touch "$tmp/denoise-mcp.conf" "$tmp/grafana.conf"
check "--managed-dir names what the role ships" 3 \
  refuse\ /etc/nginx/conf.d/hand-made.conf \
  keep\ /etc/nginx/conf.d/denoise-mcp.conf \
  keep\ /etc/nginx/conf.d/grafana.conf \
  -- --managed-dir "$tmp" --live /etc/nginx/conf.d/denoise-mcp.conf \
     --live /etc/nginx/conf.d/grafana.conf --live /etc/nginx/conf.d/hand-made.conf
rm -rf "$tmp"

# Decisions name the path the operator has to look at, and the refusal says why.
check_stderr "refusal names the file" "hand-made.conf" -- \
  --managed denoise-mcp.conf --live /etc/nginx/conf.d/hand-made.conf
check_stderr "refusal names the fix" "nginx_conf_d_purge_allow" -- \
  --managed denoise-mcp.conf --live /etc/nginx/conf.d/hand-made.conf

# A malformed invocation is a bug in the caller, not a "nothing to purge".
python3 "$P" --live /etc/nginx/conf.d/x.conf >/dev/null 2>&1
[ $? -eq 2 ] && echo "  ok: missing --managed is a usage error" \
  || { echo "  FAIL: missing --managed should exit 2, got $?"; fail=1; }

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
