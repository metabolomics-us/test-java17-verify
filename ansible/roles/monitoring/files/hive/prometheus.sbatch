#!/bin/bash
#SBATCH --job-name=iw-prometheus
#SBATCH --partition=high
#SBATCH --account=metabolomicsgrp
#SBATCH --qos=metabolomicsgrp-high-qos
#SBATCH --cpus-per-task=4
#SBATCH --mem=16G
#SBATCH --time=168:00:00
#SBATCH --requeue
#SBATCH --output=/quobyte/metabolomicsgrp/it/llm/monitoring/logs/prometheus-%j.log
#SBATCH --open-mode=append
# USR1 to the batch shell 30 min before the limit: queue our own successor.
# 30, not less: hive has been seen enforcing a limit 3 min late, and a late
# warning is a lost handoff.
#SBATCH --signal=B:USR1@1800
#
# Fleet Prometheus and telemetry in the existing CPU monitoring allocation.
# Submit: sbatch $L/monitoring/bin/prometheus.sbatch
# Discover: cat $L/state/prometheus-endpoint
# Requeue may move the job; the endpoint is published only after readiness.
set -uo pipefail
umask 077
L=/quobyte/metabolomicsgrp/it/llm
M=$L/monitoring

# Command-line sbatch options override directives. Refuse a misplaced CPU
# monitor before opening the TSDB or publishing an endpoint.
if [ -n "${SLURM_JOB_ID:-}" ] && [ "${SLURM_JOB_PARTITION:-}" != high ]; then
  echo "CPU monitoring allocations must run in high; refusing this placement" >&2
  exit 1
fi

# Nested telemetry steps need Slurm even when the submission PATH is minimal.
SLURM_BIN=/cvmfs/hpc.ucdavis.edu/sw/spack/environments/core/view/generic/slurm/bin
SRUN=$(command -v srun || printf '%s/srun' "$SLURM_BIN")
if [ ! -x "$SRUN" ]; then
  echo "srun unavailable; cannot supervise allocation telemetry" >&2
  exit 1
fi
PATH="$(dirname "$SRUN"):$PATH"
export PATH
SQUEUE=$(command -v squeue || printf '%s/squeue' "$SLURM_BIN")

# Walltime handoff (slurm-handoff.sh): near the 168 h limit this job queues its
# own successor. Without it the job TIMEOUTs and monitoring stays dark until
# someone notices -- which happened 2026-09-21 (job 23318265).
. "$M/bin/slurm-handoff.sh" || { echo "cannot load $M/bin/slurm-handoff.sh" >&2; exit 1; }

# Refuse a second job before it can overwrite the single TSDB's discovery file.
# A predecessor that is still COMPLETING (the normal case right after a
# handoff) is waited out rather than treated as a duplicate.
if ! OTHERS=$(handoff_wait_for_predecessors iw-prometheus); then
  echo "scheduler lookup failed; refusing to start without a singleton check" >&2
  exit 1
fi
if [ -n "$OTHERS" ]; then
  echo "refusing to start: iw-prometheus already running as job(s): $OTHERS" >&2
  exit 1
fi
handoff_arm iw-prometheus "$M/bin/prometheus.sbatch"

mkdir -p "$M/logs" "$M/data" || exit 1
# New private directory on every start/requeue; no concurrent append writers.
RUN_LOG_DIR=$(mktemp -d "$M/logs/prometheus-${SLURM_JOB_ID:-manual}.XXXXXX") || exit 1
mkdir "$RUN_LOG_DIR/worker-steps" || exit 1
# Apptainer defaults these to the quota-limited cluster home directory.
export APPTAINER_CACHEDIR="$RUN_LOG_DIR/apptainer-cache"
export APPTAINER_CONFIGDIR="$RUN_LOG_DIR/apptainer-config"
mkdir "$APPTAINER_CACHEDIR" "$APPTAINER_CONFIGDIR" || exit 1

REFRESH_PID=""
EXPORTER_PID=""
LCB_EXPORTER_PID=""
TELEMETRY_PID=""
PROM_PID=""
CLEANUP_GRACE_SECONDS=30
cleanup() {
  trap - EXIT
  trap '' TERM INT
  local pid alive
  local deadline=$((SECONDS + CLEANUP_GRACE_SECONDS))
  # Signal every child before waiting so shutdown proceeds concurrently. The
  # telemetry supervisor forwards TERM only to its own srun clients and waits
  # for their telemetry steps; it never signals an inference allocation.
  for pid in "$REFRESH_PID" "$EXPORTER_PID" "$LCB_EXPORTER_PID" "$TELEMETRY_PID" "$PROM_PID"; do
    [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
  done
  while (( SECONDS < deadline )); do
    alive=false
    for pid in "$REFRESH_PID" "$EXPORTER_PID" "$LCB_EXPORTER_PID" "$TELEMETRY_PID" "$PROM_PID"; do
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then alive=true; fi
    done
    "$alive" || break
    sleep 0.1
  done
  # Bound shutdown even when a child ignores TERM; never signal a process group
  # or Slurm allocation. Only PIDs captured when this shell launched them qualify.
  for pid in "$REFRESH_PID" "$EXPORTER_PID" "$LCB_EXPORTER_PID" "$TELEMETRY_PID" "$PROM_PID"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  for pid in "$REFRESH_PID" "$EXPORTER_PID" "$LCB_EXPORTER_PID" "$TELEMETRY_PID" "$PROM_PID"; do
    [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
  done
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

start_refresh() {
  local logfile
  logfile=$(mktemp "$RUN_LOG_DIR/refresh.XXXXXX.log") || return 1
  "$M/bin/refresh-targets.sh" > "$logfile" 2>&1 &
  REFRESH_PID=$!
}

start_exporter() {
  local logfile
  logfile=$(mktemp "$RUN_LOG_DIR/slurm-exporter.XXXXXX.log") || return 1
  "$L/bin/iw-slurm-exporter" > "$logfile" 2>&1 &
  EXPORTER_PID=$!
  echo "slurm-exporter started (pid $EXPORTER_PID) on $IW_EXPORTER_ADDR"
}

start_lcb_exporter() {
  local logfile
  logfile=$(mktemp "$RUN_LOG_DIR/lcb-slurm-exporter.XXXXXX.log") || return 1
  "$L/bin/lcb-slurm-exporter" > "$logfile" 2>&1 &
  LCB_EXPORTER_PID=$!
  echo "lcb-slurm-exporter started (pid $LCB_EXPORTER_PID) on $LCB_EXPORTER_ADDR:$LCB_EXPORTER_PORT"
}

start_telemetry() {
  local logfile
  logfile=$(mktemp "$RUN_LOG_DIR/worker-metrics-supervisor.XXXXXX.log") || return 1
  python3 -u "$M/bin/worker-metrics-supervisor.py" \
    --gateway-file "$L/state/gateway-url" \
    --read-token-file "$L/state/secrets/client.token" \
    --token-file "$L/state/secrets/registration.token" \
    --companion "$L/bin/iw-worker-metrics" \
    --log-dir "$RUN_LOG_DIR/worker-steps" > "$logfile" 2>&1 &
  TELEMETRY_PID=$!
  echo "worker telemetry supervisor started (pid $TELEMETRY_PID)"
}

# Preserve the established port range, config, TSDB and retention settings.
PORT=""
for p in $(seq 29090 29099); do
  if ! (exec 3<>/dev/tcp/127.0.0.1/"$p") 2>/dev/null; then PORT=$p; break; fi
done
if [ -z "$PORT" ]; then echo "no free port in 29090-29099 on $(hostname)" >&2; exit 1; fi
HOST=$(hostname -f)
echo "[$(date -Is)] prometheus starting on $HOST:$PORT job=${SLURM_JOB_ID:-none} logs=$RUN_LOG_DIR"
sed "s/__PORT__/$PORT/" "$M/prometheus.yml" > "$M/prometheus.runtime.yml" || exit 1

"$M/bin/refresh-targets.sh" --once
start_refresh || exit 1
export IW_EXPORTER_ADDR="127.0.0.1:${EXPORTER_PORT:-29899}"
IW_EXPORTER_USER=$(id -un)
export IW_EXPORTER_USER
export IW_EXPORTER_PARTITION=low
start_exporter || exit 1
export LCB_EXPORTER_ADDR=127.0.0.1
export LCB_EXPORTER_PORT="${LCB_EXPORTER_PORT:-29898}"
LCB_SLURM_USER=$(id -un)
export LCB_SLURM_USER
start_lcb_exporter || exit 1
start_telemetry || exit 1

apptainer exec --bind /quobyte "$L/apptainer/images/prometheus.sif" \
  /bin/prometheus \
    --config.file="$M/prometheus.runtime.yml" \
    --storage.tsdb.path="$M/data" \
    --storage.tsdb.retention.time=15d \
    --web.listen-address="0.0.0.0:$PORT" \
    --web.enable-lifecycle \
    --log.level=info &
PROM_PID=$!

# A failed start must not publish a new dead endpoint.
READY=false
for _ in $(seq 1 60); do
  if curl -sf --max-time 3 "http://127.0.0.1:$PORT/-/ready" >/dev/null 2>&1; then
    printf 'host\t%s\nport\t%s\njob_id\t%s\nurl\thttp://%s:%s\nstarted\t%s\n' \
      "$HOST" "$PORT" "${SLURM_JOB_ID:-none}" "$HOST" "$PORT" "$(date -Is)" \
      > "$L/state/prometheus-endpoint.tmp" || exit 1
    mv -f "$L/state/prometheus-endpoint.tmp" "$L/state/prometheus-endpoint" || exit 1
    READY=true
    echo "[$(date -Is)] ready; published $L/state/prometheus-endpoint -> $HOST:$PORT"
    break
  fi
  kill -0 "$PROM_PID" 2>/dev/null || break
  sleep 2
done
if ! "$READY"; then
  echo "prometheus did not become ready within the startup window; stopping" >&2
  exit 1
fi

# Prometheus exiting ends the job; restart each supporting process in place.
while :; do
  if ! kill -0 "$PROM_PID" 2>/dev/null; then
    wait "$PROM_PID"; rc=$?
    PROM_PID=""
    echo "[$(date -Is)] prometheus exited rc=$rc"
    exit "$rc"
  fi
  if ! kill -0 "$REFRESH_PID" 2>/dev/null; then
    wait "$REFRESH_PID" 2>/dev/null || true
    echo "[$(date -Is)] target refresh loop died; restarting"
    start_refresh || exit 1
  fi
  if ! kill -0 "$EXPORTER_PID" 2>/dev/null; then
    wait "$EXPORTER_PID" 2>/dev/null || true
    echo "[$(date -Is)] slurm-exporter died; restarting"
    start_exporter || exit 1
  fi
  if ! kill -0 "$LCB_EXPORTER_PID" 2>/dev/null; then
    wait "$LCB_EXPORTER_PID" 2>/dev/null || true
    echo "[$(date -Is)] lcb-slurm-exporter died; restarting"
    start_lcb_exporter || exit 1
  fi
  if ! kill -0 "$TELEMETRY_PID" 2>/dev/null; then
    wait "$TELEMETRY_PID" 2>/dev/null || true
    echo "[$(date -Is)] worker telemetry supervisor died; restarting"
    start_telemetry || exit 1
  fi
  handoff_poll
  sleep 30
done
