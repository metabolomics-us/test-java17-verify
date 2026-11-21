#!/usr/bin/env bash
# test-woodpecker-pipeline-timeout.sh — the server must set a pipeline-timeout
# CEILING, and nothing in front of it may cut a build before that ceiling.
#
# WHY. Woodpecker caps every per-repo timeout at WOODPECKER_MAX_PIPELINE_TIMEOUT
# (default 120 min). A repo set to 720 min was still killed at exactly 7200 s
# (herdr-engineering unit-gates, pipelines 1821/1830) because the server never
# set the ceiling. Nothing warns: the repo setting just stops applying.
# Also: nginx grpc_read_timeout is an idle limit on the agent's blocking Wait
# stream, which is quiet for the whole workflow, so it must outlast the ceiling.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEF="$ROOT/ansible/roles/woodpecker/defaults/main.yml"
ENVT="$ROOT/ansible/roles/woodpecker/templates/server.env.j2"
VHOSTS=("$ROOT/ansible/roles/woodpecker/templates/ci-vhost.j2"
        "$ROOT/ansible/roles/nginx/files/conf.d/ci.metabolomics.us.conf")
fail=0
ok(){ echo "  ok: $1"; }
no(){ echo "  FAIL: $1"; fail=1; }

num(){ sed -n "s/^$1:[ 	]*\([0-9][0-9]*\).*/\1/p" "$DEF" | head -1; }
max=$(num woodpecker_pipeline_max_timeout)
def=$(num woodpecker_pipeline_default_timeout)

echo "--- ceiling is defined and rendered"
[ -n "$max" ] && ok "woodpecker_pipeline_max_timeout = $max min" \
  || no "woodpecker_pipeline_max_timeout missing from defaults/main.yml"
grep -q '^WOODPECKER_MAX_PIPELINE_TIMEOUT={{ woodpecker_pipeline_max_timeout }}' "$ENVT" \
  && ok "server.env.j2 renders WOODPECKER_MAX_PIPELINE_TIMEOUT" \
  || no "server.env.j2 does not render WOODPECKER_MAX_PIPELINE_TIMEOUT (Woodpecker then caps every repo at 120 min)"

echo "--- default <= max, max >= 720 (12 h)"
if [ -n "$max" ] && [ -n "$def" ]; then
  [ "$def" -le "$max" ] && ok "default $def <= max $max" || no "default $def > max $max"
  [ "$max" -ge 720 ] && ok "max $max >= 720" || no "max $max < 720 (12 h pipelines are required)"
fi

echo "--- nginx idle timeout outlasts the ceiling"
for f in "${VHOSTS[@]}"; do
  for d in grpc_read_timeout grpc_send_timeout; do
    s=$(sed -n "s/^[ 	]*${d}[ 	]*\([0-9][0-9]*\)s;.*/\1/p" "$f" | head -1)
    if [ -z "$s" ]; then no "$(basename "$f"): $d not found"
    elif [ -n "$max" ] && [ "$s" -gt $((max * 60)) ]; then ok "$(basename "$f"): $d ${s}s > ${max} min"
    else no "$(basename "$f"): $d ${s}s <= pipeline ceiling ${max:-?} min"; fi
  done
done

echo "--- $([ "$fail" -eq 0 ] && echo 'pipeline timeout chain is consistent' || echo 'SEE FAILURES ABOVE')"
exit "$fail"
