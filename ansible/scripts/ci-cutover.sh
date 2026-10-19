#!/usr/bin/env bash
# Move Woodpecker CI (ci.metabolomics.us) between hosts without a human in the loop.
#
#   scripts/ci-cutover.sh            fry -> whiteale   (the planned move)
#   scripts/ci-cutover.sh --rollback whiteale -> fry
#   scripts/ci-cutover.sh --check    preflight only, change nothing
#   --force                          proceed even if pipelines are still running
#
# Both hosts talk to ONE database (hazy), so the old server is stopped BEFORE
# the new one starts: two servers on one database would both schedule work.
# Everything the new host needs is staged first by
#   ansible-playbook site.yml --limit kvm-node-12 --tags docker,nginx,woodpecker -e woodpecker_start=false
# so the downtime here is the stop, a converge that only starts services, and
# one DNS change (TTL 300). Hive's agents dial the HOSTNAME, so they follow DNS
# and reconnect on their own; no hive-side change is needed.
set -euo pipefail
cd "$(dirname "$0")/.."

ZONE=Z2ANBWTR462YC8; NAME=ci.metabolomics.us.; HOST=ci.metabolomics.us
NEW_HOST=whiteale.fiehnlab.ucdavis.edu; NEW_IP=128.120.143.172
OLD_HOST=fry.fiehnlab.ucdavis.edu;      OLD_IP=128.120.136.17
MODE=cutover; FORCE=0
for a in "$@"; do case "$a" in
  --rollback) MODE=rollback ;; --check) MODE=check ;; --force) FORCE=1 ;;
  *) echo "unknown option $a" >&2; exit 2 ;; esac; done

log(){ printf '\033[1m==>\033[0m %s\n' "$*"; }
die(){ printf '\033[1;31m==> FAIL:\033[0m %s\n' "$*" >&2; exit 1; }
dsn(){ ansible-vault view group_vars/all/vault.yml | sed -n 's/^vault_woodpecker_database_dsn: "\(.*\)"$/\1/p'; }
sql(){ psql "$(dsn)" -At -F ' | ' -c "$1" 2>&1 | grep -v '^Warning: No existing cluster'; }
set_dns(){ aws route53 change-resource-record-sets --hosted-zone-id "$ZONE" --change-batch "{\"Comment\":\"ci cutover\",\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"$NAME\",\"Type\":\"A\",\"TTL\":300,\"ResourceRecords\":[{\"Value\":\"$1\"}]}}]}" --query 'ChangeInfo.Status' --output text; }
healthy(){ curl -fsS -m 15 --resolve "$HOST:443:$1" "https://$HOST/healthz" >/dev/null 2>&1; }

preflight(){
  log "preflight"
  ssh -o BatchMode=yes "$NEW_HOST" true || die "cannot ssh to $NEW_HOST"
  ssh -o BatchMode=yes "$OLD_HOST" true || die "cannot ssh to $OLD_HOST"
  [ -n "$(dsn)" ] || die "vault_woodpecker_database_dsn is empty; run scripts/ci-import-secrets.sh"
  ssh "$NEW_HOST" 'cd /; sudo test -f /etc/woodpecker/server.env && sudo test -f /etc/oauth2-proxy/ci.env \
     && sudo ls /var/lib/woodpecker/images/ | grep -q "^woodpecker-server-" \
     && sudo test -e /etc/letsencrypt/live/ci.metabolomics.us/fullchain.pem \
     && test -f /etc/systemd/system/woodpecker-server.service' \
     || die "$NEW_HOST is not staged; run the stage command in this script's header"
  log "database: $(sql "select count(*) || ' repos, ' || (select count(*) from pipelines) || ' pipelines' from repos")"
  local live; live=$(sql "select count(*) from pipelines where status in ('running','pending') and updated > extract(epoch from now() - interval '30 minutes')")
  log "pipelines active in the last 30 min: $live"
  if [ "$live" != "0" ] && [ "$FORCE" != 1 ] && [ "$MODE" = cutover ]; then
    die "$live pipeline(s) are still active; they would fail. Wait, or pass --force."; fi
}

start_new(){  # $1 host   $2 ansible limit
  log "converging $1 with services enabled"
  ~/.local/bin/ansible-playbook site.yml --limit "$2" --tags docker,nginx,woodpecker \
     -e "ansible_host=$1" </dev/null 2>&1 | grep -E 'fatal|FAILED|RECAP|ERROR' | cat
}

case "$MODE" in
check) preflight; log "ok: nothing changed" ;;
cutover)
  preflight
  log "stopping Woodpecker on fry (server, agent, ci proxy; NOT the status/grafana oauth2-proxy container)"
  ssh "$OLD_HOST" 'sudo systemctl disable --now oauth2-proxy-ci woodpecker-server woodpecker-agent'
  start_new "$NEW_HOST" kvm-node-12
  log "waiting for the new server"
  for i in $(seq 1 30); do ssh "$NEW_HOST" 'curl -fsS -m 5 http://127.0.0.1:8000/healthz' >/dev/null 2>&1 && break; sleep 4; [ "$i" = 30 ] && die "server did not come up; run with --rollback"; done
  healthy "$NEW_IP" || die "https health via $NEW_IP failed; run with --rollback"
  log "flipping DNS $HOST -> $NEW_IP"; set_dns "$NEW_IP" >/dev/null
  for i in $(seq 1 30); do [ "$(dig +short "$HOST" | tail -1)" = "$NEW_IP" ] && break; sleep 5; done
  log "agents seen by the server in the last 10 minutes:"
  sleep 60
  sql "select name, backend, to_timestamp(last_contact)::text from agents where last_contact > extract(epoch from now() - interval '10 minutes') order by last_contact desc limit 10" || true
  log "done. Rollback: scripts/ci-cutover.sh --rollback"
  ;;
rollback)
  log "stopping Woodpecker on whiteale"
  ssh "$NEW_HOST" 'sudo systemctl stop woodpecker-agent oauth2-proxy-ci woodpecker-server'
  log "starting fry's"
  ssh "$OLD_HOST" 'sudo systemctl enable --now woodpecker-server woodpecker-agent oauth2-proxy-ci'
  for i in $(seq 1 30); do healthy "$OLD_IP" && break; sleep 4; [ "$i" = 30 ] && die "fry did not come up"; done
  set_dns "$OLD_IP" >/dev/null; log "DNS back on fry ($OLD_IP)" ;;
esac
