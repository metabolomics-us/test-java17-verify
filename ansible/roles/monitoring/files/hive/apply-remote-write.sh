#!/usr/bin/env bash
# Point hive's Prometheus at whiteale's remote-write receiver, in ONE ssh
# session to hive.
#
# Run from a machine that can reach both whiteale (sudo) and gw@hive -- bender.
# hive's Slurm gateway rate-limits SSH, which is half the reason this push
# exists, so this deliberately opens exactly one session there and never
# retries. Idempotent: rerunning replaces the token and skips the append.
#
#   bash apply-remote-write.sh            # apply
#   bash apply-remote-write.sh --check    # say what it would do, change nothing
#
# The token goes over stdin, never argv: argv is readable by every process on
# both hosts.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
HIVE=${HIVE_SSH:-gw@hive.hpc.ucdavis.edu}
WHITEALE=${WHITEALE_SSH:-whiteale.fiehnlab.ucdavis.edu}
MODE=${1:-apply}
LLM_ROOT=${LLM_ROOT:-/quobyte/metabolomicsgrp/it/llm}   # override only for tests

token=$(ssh -o BatchMode=yes "$WHITEALE" \
  'sudo bash -c "cd /root/cluster/ansible && ansible-vault view group_vars/all/vault.yml"' \
  | sed -n 's/^vault_hive_remote_write_token: "\(.*\)"$/\1/p')
if [[ ! $token =~ ^[0-9a-f]{64}$ ]]; then
  echo "could not read vault_hive_remote_write_token from $WHITEALE" >&2
  exit 1
fi

snippet=$(cat "$HERE/remote_write.yml")

# Everything below the marker runs on hive. Values are passed as shell
# assignments on stdin, then the body.
{
  printf 'MODE=%q\nTOKEN=%q\nSNIPPET=%q\nL=%q\n' "$MODE" "$token" "$snippet" "$LLM_ROOT"
  cat <<'REMOTE'
set -euo pipefail
M=$L/monitoring
EP=$L/state/prometheus-endpoint
# The file is "key<TAB>value" per line (written by prometheus.sbatch); key=value
# is accepted too.
field() { awk -v k="$1" '{ sub(/\r$/, "") } $1 == k { print $2; exit } index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$EP"; }
url=$(field url)
port=$(field port)
[[ $url =~ ^http://[A-Za-z0-9.-]+:[0-9]+$ && $port =~ ^[0-9]+$ ]] || { echo "bad endpoint file $EP" >&2; exit 1; }
echo "hive Prometheus: $url"
code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' "$url/-/ready" || true)
[[ $code == 200 ]] || { echo "hive Prometheus at $url is not answering (/-/ready: $code); is its Slurm job still running?" >&2; exit 1; }
if grep -q '^remote_write:' "$M/prometheus.yml"; then have=yes; else have=no; fi
echo "remote_write already in prometheus.yml: $have"
if [[ $MODE == --check ]]; then
  echo "check only: would write $M/secrets/remote-write-token, append the snippet if absent,"
  echo "regenerate prometheus.runtime.yml (port $port) and POST $url/-/reload"
  exit 0
fi
install -d -m 0700 "$M/secrets"
( umask 077; printf %s "$TOKEN" > "$M/secrets/remote-write-token" )
ts=$(date +%Y%m%d-%H%M%S)
cp -p "$M/prometheus.yml" "$M/prometheus.yml.bak-remote-write-$ts"
if [[ $have == no ]]; then printf '\n%s\n' "$SNIPPET" >> "$M/prometheus.yml"; fi
sed "s/__PORT__/$port/" "$M/prometheus.yml" > "$M/prometheus.runtime.yml.new"
if command -v promtool >/dev/null; then promtool check config "$M/prometheus.runtime.yml.new"; fi
mv "$M/prometheus.runtime.yml.new" "$M/prometheus.runtime.yml"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$url/-/reload")
echo "reload: HTTP $code"
[[ $code == 200 ]] || { echo "reload refused; backup is $M/prometheus.yml.bak-remote-write-$ts" >&2; exit 1; }
sleep ${SETTLE:-45}
q() { curl -s "$url/api/v1/query" --data-urlencode "query=$1" | python3 -c 'import sys,json; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "none")'; }
echo "samples sent:   $(q 'sum(prometheus_remote_storage_samples_total)')"
echo "samples failed: $(q 'sum(prometheus_remote_storage_samples_failed_total)')"
echo "send errors:    $(q 'sum(increase(prometheus_remote_storage_samples_failed_total[1m]))')"
REMOTE
} | if [[ $HIVE == local ]]; then bash -s; else ssh -o BatchMode=yes -o ConnectionAttempts=1 "$HIVE" bash -s; fi

if [[ $MODE != --check && $HIVE != local ]]; then
  echo "whiteale side (fresh iw_* series from hive):"
  ssh -o BatchMode=yes "$WHITEALE" \
    "curl -s http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=count(up{job=~\"iw-slurm|lcb-slurm\"})'"
  echo
fi
