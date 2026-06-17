#!/usr/bin/env bash
#
# reprovision-node.sh — re-provision one compute node and verify it enters service.
# Runs on the head node as root. Idempotent: safe to re-run.
#
# Automates the scratch-mount acceptance loop (spec 2026-06-17):
#   1. re-register the node in Warewulf with the current disk layout (/localscratch)
#   2. rebuild the overlay
#   3. reboot the node (SSH `systemctl reboot`, or IPMI fallback)
#   4. wait for it to come back
#   5. verify node-local scratch mounts, no systemd ordering cycle, automounts armed
#   6. resume it in Slurm and confirm it stays IDLE (TmpDisk satisfied)
#
# Usage (on the head):
#   ./scripts/reprovision-node.sh [NODE]            # NODE defaults to kvm-node-9
# Env:
#   HEAD_IP=192.168.5.31  GATEWAY=192.168.5.1  DNS=192.168.5.1   (defaults shown)
#   CSV=inventory/macs.csv  TMPFS=/localscratch
#   REBOOT=ssh|ipmi|none     (default ssh; `none` = you reboot it yourself, script waits)
#   IPMI_HOST=... IPMI_USER=... IPMI_PASSWORD=...   (only when REBOOT=ipmi; never stored)
#   WAIT_DOWN=120  WAIT_UP=600   (seconds to wait for the node to drop / return)
#   DRY_RUN=1                 (print actions instead of executing)
#
# Exit code: 0 only if every verification gate passes.
set -euo pipefail

NODE="${1:-kvm-node-9}"
HEAD_IP="${HEAD_IP:-192.168.5.31}"
GATEWAY="${GATEWAY:-192.168.5.1}"
DNS="${DNS:-192.168.5.1}"
CSV="${CSV:-inventory/macs.csv}"
TMPFS="${TMPFS:-/localscratch}"
REBOOT="${REBOOT:-ssh}"
WAIT_DOWN="${WAIT_DOWN:-120}"
WAIT_UP="${WAIT_UP:-600}"
DIR="$(cd "$(dirname "$0")" && pwd)"
DRY_RUN="${DRY_RUN:-0}"

run(){ if [ "$DRY_RUN" = "1" ]; then echo "+ $*"; else "$@"; fi; }
say(){ printf '\n=== %s ===\n' "$*" >&2; }
die(){ echo "FAIL: $*" >&2; exit 1; }

# Node IP from the spec rule: kvm-node-N -> 192.168.5.(19+N).
n="${NODE##*-}"; [[ "$n" =~ ^[0-9]+$ ]] || die "cannot derive IP from node name '$NODE'"
NODE_IP="192.168.5.$((19 + n))"
# ssh into a compute node: batch-mode, tolerant of host-key churn across reinstalls.
NSSH=(ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 "root@${NODE_IP}")
nssh(){ if [ "$DRY_RUN" = "1" ]; then echo "+ ssh root@${NODE_IP} $*"; return 0; fi; "${NSSH[@]}" "$@"; }

# 1. Re-register the node (reuse ww-register-nodes.sh; exclude every OTHER node so
#    only this one is (re)added). Delete first — `wwctl node add` errors if it exists.
say "1/6 re-register ${NODE} (fspath ${TMPFS})"
others="$(CSV="$CSV" python3 - "$CSV" "$NODE" <<'EOF'
import csv, sys
csv_path, keep = sys.argv[1], sys.argv[2]
seen = []
with open(csv_path) as f:
    for row in csv.DictReader(f):
        node = row.get('node', '')
        if node and node != keep and node not in seen:
            seen.append(node)
print(" ".join(seen))
EOF
)"
run wwctl node delete "$NODE" --yes || true   # tolerate "not found" on a fresh run
# Invoke the registration script directly (not via run()) so the env prefix reliably
# reaches the child process; honour DRY_RUN by passing it through.
if [ "$DRY_RUN" = "1" ]; then
  echo "+ EXCLUDE='$others' GATEWAY=$GATEWAY CSV=$CSV $DIR/ww-register-nodes.sh"
  DRY_RUN=1 EXCLUDE="$others" GATEWAY="$GATEWAY" CSV="$CSV" "$DIR/ww-register-nodes.sh"
else
  EXCLUDE="$others" GATEWAY="$GATEWAY" CSV="$CSV" "$DIR/ww-register-nodes.sh"
fi

# 2. Rebuild the overlay so the node gets its new ignition/fstab on next boot.
say "2/6 rebuild overlay"
run wwctl overlay build

# 3. Reboot the node.
say "3/6 reboot ${NODE} (${NODE_IP}) via ${REBOOT}"
case "$REBOOT" in
  ssh)  nssh 'systemctl reboot' || die "ssh reboot failed — node unreachable at ${NODE_IP}; set REBOOT=ipmi or REBOOT=none" ;;
  ipmi) if [ -z "${IPMI_HOST:-}" ] || [ -z "${IPMI_USER:-}" ] || [ -z "${IPMI_PASSWORD:-}" ]; then
          die "REBOOT=ipmi needs IPMI_HOST, IPMI_USER and IPMI_PASSWORD in the environment"
        fi
        export IPMI_PASSWORD   # ipmitool -E reads the credential from the env, never argv
        run ipmitool -I lanplus -H "$IPMI_HOST" -U "$IPMI_USER" -E chassis power cycle ;;
  none) echo "REBOOT=none — reboot ${NODE} yourself now; the script will wait." >&2 ;;
  *)    die "unknown REBOOT method '$REBOOT' (use ssh|ipmi|none)" ;;
esac

if [ "$DRY_RUN" = "1" ]; then say "DRY_RUN: skipping wait + on-node verification"; echo "DRY-RUN OK" >&2; exit 0; fi

# 4. Wait for it to drop (best-effort) then return on SSH.
say "4/6 wait for ${NODE} to come back (down<=${WAIT_DOWN}s, up<=${WAIT_UP}s)"
for _ in $(seq "$WAIT_DOWN"); do "${NSSH[@]}" true 2>/dev/null || break; sleep 1; done
ok=0; for _ in $(seq "$WAIT_UP"); do if "${NSSH[@]}" true 2>/dev/null; then ok=1; break; fi; sleep 5; done
[ "$ok" = 1 ] || die "${NODE} did not return on SSH within ${WAIT_UP}s"

# 5. On-node verification gates.
say "5/6 verify on ${NODE}"
mnt="$("${NSSH[@]}" "findmnt -no SOURCE,FSTYPE,SIZE ${TMPFS}" 2>/dev/null || true)"
[ -n "$mnt" ] || die "${TMPFS} is not mounted on ${NODE}"
echo "  ${TMPFS}: ${mnt}"
case "$mnt" in *ext4*) : ;; *) die "${TMPFS} is not ext4 (got: ${mnt})" ;; esac

if "${NSSH[@]}" "journalctl -b --no-pager | grep -qi 'ordering cycle'" 2>/dev/null; then
  die "systemd reported an ordering cycle on ${NODE} (journalctl -b)"
fi
echo "  no systemd ordering cycle"

for u in scratch.automount home.automount opt-ohpc-pub.automount; do
  st="$("${NSSH[@]}" "systemctl is-active $u" 2>/dev/null || true)"
  echo "  $u: ${st:-unknown}"
  case "$st" in active|activating) : ;; *) die "$u not armed on ${NODE} (state: ${st:-unknown})" ;; esac
done

# slurmd itself must reach active — a node can register yet be unusable (e.g. a missing
# runtime library). slurmd is Type=notify and may sit in 'activating' for ~a minute while
# the down storage tier's automount access (RPATH touches /opt/ohpc/pub) times out, so
# POLL rather than check once (up to ~90s).
sd=""
for _ in $(seq 1 18); do
  sd="$("${NSSH[@]}" "systemctl is-active slurmd" 2>/dev/null || true)"
  [ "$sd" = active ] && break
  sleep 5
done
echo "  slurmd: ${sd:-unknown}"
[ "$sd" = active ] || die "slurmd not active on ${NODE} (state: ${sd:-unknown}) — see 'journalctl -u slurmd' on ${NODE_IP}"

# 6. Resume in Slurm and confirm it stays out of DRAIN/INVAL.
say "6/6 resume ${NODE} in Slurm and confirm state"
run scontrol update "nodename=${NODE}" state=resume reason=scratch-fix || true
sleep 5
state="$(scontrol show node "$NODE" | tr ' ' '\n' | grep -E '^State=' | head -1)"
tmp="$(scontrol show node "$NODE" | tr ' ' '\n' | grep -E '^TmpDisk=' | head -1)"
echo "  ${state}  ${tmp}"
case "$state" in
  *DRAIN*|*INVAL*|*DOWN*) die "${NODE} still ${state} — not in service" ;;
esac

say "PASS: ${NODE} re-provisioned, ${TMPFS} mounted, ${state}, ${tmp}"
