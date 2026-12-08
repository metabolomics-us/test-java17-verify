#!/usr/bin/env bash
# Explicit live smoke test. Offline CI must never invoke this script.
set -euo pipefail
if [ "$#" -ne 1 ]; then
  echo "Usage: $0 <Whiteale SSH host>" >&2
  exit 2
fi
ssh -o BatchMode=yes "$1" bash -s <<'REMOTE'
set -euo pipefail
[ "$(systemctl show woodpecker-agent.service -p ActiveState --value)" = inactive ]
[ "$(systemctl show woodpecker-agent.service -p UnitFileState --value)" = disabled ]
systemctl show woodpecker-agent.service -p ExecCondition --value | grep '/usr/bin/false' >/dev/null
if ! systemctl is-active --quiet wpci-project-dispatch.timer; then
  [ "$(systemctl is-active wpci-docker-pool.timer)" = active ]
fi
containers=$(docker --host=unix:///var/run/docker.sock ps --format '{{.Names}}|{{.Label "com.docker.compose.project"}}')
if printf '%s\n' "$containers" | grep -E '^wp_|^woodpecker-agent[|]|[|]agar-e2e-' >/dev/null; then
  echo 'Direct CI agent, build containers, or detached CI stacks remain on the head' >&2
  exit 1
fi
watchdog=$(docker --host=unix:///var/run/docker.sock ps --all --filter 'name=^/woodpecker-agent-watchdog$' --quiet)
[ -z "$watchdog" ]
workers=$(squeue -h -n wpci-whiteale-project,wpci-whiteale-docker -t RUNNING -o '%i %t %C %m %N')
printf '%s\n' "$workers"
echo 'Live Slurm-only head CI checks passed'
REMOTE

workers=$(ssh -o BatchMode=yes "$1" "squeue -h -n wpci-whiteale-project,wpci-whiteale-docker -t RUNNING -o '%i'")
if [ -z "$workers" ]; then
  echo 'Head policy verified; no active allocation is available for a container smoke test'
  exit 0
fi
while IFS= read -r job; do
  [[ "$job" =~ ^[0-9]+$ ]] || continue
  if ssh -o BatchMode=yes "$1" "srun --jobid=$job --overlap --nodes=1 --ntasks=1 --cpus-per-task=1 --time=00:02:00 python3 - $job" \
      < "$(dirname "$0")/verify-slurm-docker-allocation.py"; then
    exit 0
  fi
done <<< "$workers"
echo 'No ready Slurm Docker allocation passed containment verification' >&2
exit 1
