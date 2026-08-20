#!/usr/bin/env bash
#
# rolling-reboot-compute.sh — reboot compute nodes one at a time, waiting for
# each to leave and return to `idle` in Slurm before moving to the next.
# Run FROM THE HEAD (needs direct root SSH to each compute node, which the
# head has via /root/.ssh/cluster). Used any time a compute-image rebuild
# needs to reach running nodes (e.g. after scripts/ww-build-image.sh changes)
# -- most recently for PR #106's CVMFS/slurm module-shadowing fix, and again
# for the Spack Slurm cutover (docs/superpowers/specs/
# 2026-08-19-slurm-spack-version-parity-design.md).
#
# Usage (on the head): ./scripts/rolling-reboot-compute.sh
# Env: NODES="1 3 4 5 6 7 8 9"  WAIT_DOWN=150  WAIT_UP=600
set -uo pipefail

NODES="${NODES:-1 3 4 5 6 7 8 9}"
WAIT_DOWN="${WAIT_DOWN:-150}"
WAIT_UP="${WAIT_UP:-600}"

for n in $NODES; do
  node="kvm-node-$n"
  echo "=== $node: current state ==="
  sinfo -h -n "$node" -o "%T"

  echo "=== $node: rebooting ==="
  ssh -o ConnectTimeout=8 -o BatchMode=yes "$node" "systemctl reboot" \
    || echo "WARN: reboot command failed for $node"

  echo "=== $node: waiting for it to leave idle/drop ==="
  elapsed=0; st="idle"
  while [ "$elapsed" -lt "$WAIT_DOWN" ] && [ "$st" = "idle" ]; do
    sleep 5; elapsed=$((elapsed + 5))
    st=$(sinfo -h -n "$node" -o "%T" 2>/dev/null | head -1)
  done

  echo "=== $node: waiting for it to return to idle (up to ${WAIT_UP}s) ==="
  ok=0; elapsed=0
  while [ "$elapsed" -lt "$WAIT_UP" ]; do
    st=$(sinfo -h -n "$node" -o "%T" 2>/dev/null | head -1)
    if [ "$st" = "idle" ]; then ok=1; break; fi
    sleep 5; elapsed=$((elapsed + 5))
  done

  if [ "$ok" = "1" ]; then
    bt=$(ssh -o ConnectTimeout=8 -o BatchMode=yes "$node" "uptime -s" 2>/dev/null)
    echo "=== $node: back to idle, boot time: $bt ==="
  else
    echo "!!! $node: did NOT return to idle within ${WAIT_UP}s, state=$st !!!"
  fi
done
echo "=== ROLLING REBOOT COMPLETE ==="
