# shellcheck shell=bash
# Sourced by long-running service jobs (prometheus.sbatch) so they outlive
# their walltime: Slurm warns the batch shell with USR1 shortly before the
# limit (#SBATCH --signal=B:USR1@<seconds>), and the job then queues its own
# successor to start once it has ended.
#
# Why this shape:
# - afterany, not a second copy now: the successor must not share the TSDB
#   (or any single-writer state) with the job it replaces.
# - an explicit "successor already pending?" check, not singleton: a
#   command-line --dependency REPLACES any #SBATCH --dependency=singleton, which
#   once let 104 copies of a service pile up.
# - SLURM_*/SBATCH_* are cleared before submitting: inside a job they describe
#   THIS allocation, and sbatch reads several of them as defaults.
# - it only submits; it never cancels or signals anything.
#
# Usage in the job script:
#   . "$M/bin/slurm-handoff.sh"
#   handoff_arm iw-prometheus "$M/bin/prometheus.sbatch"
#   ...in the supervision loop:  handoff_poll
# The USR1 trap only sets a flag; the loop does the work, so a trap firing
# mid-command cannot interleave with it.

HANDOFF_REQUESTED=false
HANDOFF_DONE=false
HANDOFF_NAME=""
HANDOFF_SCRIPT=""

handoff_arm() {
  HANDOFF_NAME=$1
  HANDOFF_SCRIPT=$2
  trap 'HANDOFF_REQUESTED=true' USR1
}

handoff_poll() {
  "$HANDOFF_REQUESTED" || return 0
  "$HANDOFF_DONE" && return 0
  HANDOFF_DONE=true
  local slurm_bin=/cvmfs/hpc.ucdavis.edu/sw/spack/environments/core/view/generic/slurm/bin
  local sq sb pending new
  sq=$(command -v squeue || printf '%s/squeue' "$slurm_bin")
  sb=$(command -v sbatch || printf '%s/sbatch' "$slurm_bin")
  if ! pending=$("$sq" -h -u "$(id -un)" -n "$HANDOFF_NAME" -t PD -o '%i' 2>/dev/null); then
    echo "[$(date -Is)] handoff: squeue failed; NOT queueing a successor (check by hand)" >&2
    return 0
  fi
  if [ -n "$pending" ]; then
    echo "[$(date -Is)] handoff: successor already pending ($pending); not queueing another"
    return 0
  fi
  new=$(
    for v in $(compgen -e); do
      case $v in SLURM_*|SBATCH_*|SALLOC_*) unset "$v" ;; esac
    done
    "$sb" --parsable --dependency="afterany:${SLURM_JOB_ID_SAVED}" "$HANDOFF_SCRIPT"
  ) || { echo "[$(date -Is)] handoff: sbatch FAILED; no successor queued" >&2; return 0; }
  echo "[$(date -Is)] handoff: queued successor job $new (starts after ${SLURM_JOB_ID_SAVED} ends)"
}

# The subshell above unsets SLURM_JOB_ID, so remember it first.
SLURM_JOB_ID_SAVED=${SLURM_JOB_ID:-0}

# A successor can start while its predecessor is still COMPLETING. Wait that
# out instead of treating it as a live duplicate and refusing to start, which
# would end the chain in silence. Prints the jobs still present after the wait.
handoff_wait_for_predecessors() {
  local name=$1 sq jobs others
  local slurm_bin=/cvmfs/hpc.ucdavis.edu/sw/spack/environments/core/view/generic/slurm/bin
  sq=$(command -v squeue || printf '%s/squeue' "$slurm_bin")
  for _ in $(seq 1 18); do
    jobs=$("$sq" -h -u "$(id -un)" -n "$name" -t R,S,CG -o '%i %t' 2>/dev/null) || return 1
    others=$(printf '%s\n' "$jobs" | awk -v me="${SLURM_JOB_ID:-0}" 'NF && $1 != me')
    [ -z "$others" ] && return 0
    # Only a COMPLETING predecessor is worth waiting for; a running one is a
    # real duplicate.
    printf '%s\n' "$others" | awk '$2 != "CG" { found=1 } END { exit !found }' && break
    sleep 10
  done
  printf '%s\n' "$others" | awk '{print $1}'
}
