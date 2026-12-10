#!/usr/bin/env bash
# Monitor the hive failover pool from the workstation, where the Woodpecker
# token exists. Runs the API half locally and the Slurm half over ssh, because
# the token is NOT on the head (verified: reading it there fails, and the API
# returns 401 unauthenticated).
#
# WHY THREE SOURCES. The pool's health is not readable from any one command:
#   the API    shows whether the backlog is shrinking -- the question that
#              matters, since a pool can be healthy and still lose to arrival.
#   sacct      is the only view that shows RUNNING and COMPLETED agents.
#   squeue     shows QUEUED only. A healthy pool running one agent at a time
#              looks identical to a dead one here, which is the misreading that
#              produced a wrong conclusion in this session.
#
# Usage: ./monitor-failover.sh [interval_seconds]
set -uo pipefail

INTERVAL="${1:-300}"
HERE="$(cd "$(dirname "$0")" && pwd)"
LOG="${HERE}/failover-monitor.log"
TOKEN="$(cat "$HOME/.config/woodpecker/token" 2>/dev/null)"
API="https://ci.metabolomics.us/api/queue/info"
HOST=woodpecker-ci

if [[ -z "$TOKEN" ]]; then
  echo "ERROR: no Woodpecker token at ~/.config/woodpecker/token" >&2
  exit 1
fi

echo "monitoring every ${INTERVAL}s -> $LOG"
echo "  API locally, Slurm over ssh to ${HOST}"
echo "  (sacct is truth for agent progress; squeue alone looks empty by design)"

tick() {
  local ts pending running api slurm completed running_agents queued

  ts="$(date -u +%H:%M:%S)"

  api="$(curl -s --max-time 20 -H "Authorization: Bearer $TOKEN" "$API" 2>/dev/null)"
  # The API pretty-prints, so the line reads  "pending_count": 24  with a space
  # after the colon. A pattern written as "pending_count":[0-9]* matches NOTHING
  # against that and silently yields empty counts -- the bug this replaces. Allow
  # optional whitespace and take the digits after the colon separately.
  pending="$(printf '%s' "$api" | grep -o '"pending_count":[[:space:]]*[0-9]*' | head -1 | grep -o '[0-9]*$')"
  running="$(printf '%s' "$api" | grep -o '"running_count":[[:space:]]*[0-9]*' | head -1 | grep -o '[0-9]*$')"

  # One ssh round-trip for all three Slurm figures. The sacct --format widths are
  # explicit because a narrow format truncates the 22-char job name and the grep
  # then matches nothing, which reads as "zero agents" instead of as an error.
  #
  # The -S window uses a relative time (now-24hours), not a wall-clock time like
  # 18:00. A wall-clock start means "today at 18:00", so running the monitor at
  # 10:00 sees no history (start is later today) and after midnight the previous
  # evening is dropped. Both produce false "0 agents completed" alerts. A relative
  # window always sees the last 24 hours regardless of when it runs.
  #
  # squeue also defaults to truncating job names to 8 chars (%.8j), so a
  # 13-character substring like 'hive-failover' can never match without an
  # explicit wide format. Without -o '%.30j', queued_agents is always 0.
  slurm="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" \
    'sacct -S now-24hours --format="State%12,JobName%24" --noheader 2>/dev/null | grep -i failover; echo "---"; squeue --me -h -o "%.30j" 2>/dev/null | grep -c hive-failover' 2>/dev/null)"

  completed="$(printf '%s' "$slurm" | sed -n '1,/^---$/p' | awk '$1=="COMPLETED"' | grep -c . || true)"
  running_agents="$(printf '%s' "$slurm" | sed -n '1,/^---$/p' | awk '$1=="RUNNING"' | grep -c . || true)"
  queued="$(printf '%s' "$slurm" | tail -1 | tr -d '[:space:]')"

  printf '%s  pending=%-4s running=%-3s | agents: done=%-3s live=%-2s queued=%s\n' \
    "$ts" "${pending:-?}" "${running:-?}" "${completed:-?}" "${running_agents:-?}" "${queued:-?}" | tee -a "$LOG"

  # Alerts. Stated plainly so the reader knows what each one means.
  if [[ -n "${pending:-}" ]] && (( pending > 40 )); then
    printf '   ALERT pending=%s: the pool is losing to arrival rate.\n' "$pending" | tee -a "$LOG"
  fi
  if [[ "${completed:-0}" == "0" ]]; then
    printf '   ALERT no agent COMPLETED yet. Check sacct -- squeue does not\n' | tee -a "$LOG"
    printf '         show running agents, so an empty squeue is not proof.\n' | tee -a "$LOG"
  fi
  if [[ -z "${pending:-}" ]]; then
    printf '   WARN API unreachable (token or network); Slurm figures still valid.\n' | tee -a "$LOG"
  fi
}

while :; do tick; sleep "$INTERVAL"; done