#!/usr/bin/env bash
# power-compute.sh — PXE-boot compute nodes into the Warewulf golden image.
#
# Run from the head once bmc_head_iface is configured (the head's leg on VLAN 40, the .40.x BMC
# network; see docs/runbooks/bmc-access.md), otherwise from the VLAN 40 workstation. Compute
# nodes are STATELESS — booting them re-images from the head's golden image, it never wipes a
# stateful disk. So per node this just sets a one-time PXE boot and powers on (no disk-first after,
# unlike storage). Registration/slurm config stay head-side Ansible (Phase 1); this script only
# does the IPMI power/PXE the workstation is uniquely able to reach, then (optionally) waits for
# each node to reach `idle` in Slurm by polling sinfo on the head.
#
# Never stores credentials in the repo — IPMI_USER/IPMI_PASSWORD come from the environment, and
# when BOTH are unset from the root-only /etc/fiehnlab/bmc-admin that the bmc role deploys on the
# head (BMC_CREDENTIAL_FILE overrides the path). The environment always wins.
#   IPMI_USER=<bmc-user> IPMI_PASSWORD='<pw>' ./bootstrap/power-compute.sh                 # all compute, fire-and-forget
#   IPMI_USER=<bmc-user> IPMI_PASSWORD='<pw>' WAIT=1 ./bootstrap/power-compute.sh          # all, then wait for idle
#   IPMI_USER=<bmc-user> IPMI_PASSWORD='<pw>' NODES="9" WAIT=1 ./bootstrap/power-compute.sh # just kvm-node-9
#   IPMI_USER=<bmc-user> IPMI_PASSWORD='<pw>' ACTION=status ./bootstrap/power-compute.sh   # just report power state
# Env: NODES="1 3 4 5 6 7 8 9"  ACTION=on|off|status|cycle (default on)  WAIT=0/1
#      HEAD=root@192.168.5.31   SLURM_WAIT=900 (max s to reach idle)  STAGGER=4  DRY_RUN=0
set -euo pipefail
# Read the credential file only for what the environment leaves unset, so a partial override
# (say IPMI_USER=other) is not replaced and the file's values never clobber the env. Its
# IPMI_USER/IPMI_PASSWORD are the COMPUTE BMC credentials; IPMI_ADMIN_PASSWORD is not read here.
BMC_CREDENTIAL_FILE="${BMC_CREDENTIAL_FILE:-/etc/fiehnlab/bmc-admin}"
# Parsed with sed, never `.`-sourced: the file is data, and sourcing it would run whatever
# a tampered root file contained inside a script that holds the BMC password.
cred_get(){ sed -n "s/^$1='\\(.*\\)'\$/\\1/p" "$BMC_CREDENTIAL_FILE" | head -n1; }
if [ -r "$BMC_CREDENTIAL_FILE" ]; then
  [ -n "${IPMI_USER:-}" ] || IPMI_USER="$(cred_get IPMI_USER)"
  [ -n "${IPMI_PASSWORD:-}" ] || IPMI_PASSWORD="$(cred_get IPMI_PASSWORD)"
fi
: "${IPMI_USER:?set IPMI_USER (or deploy $BMC_CREDENTIAL_FILE with the bmc role)}"; : "${IPMI_PASSWORD:?set IPMI_PASSWORD (never stored in the repo)}"
export IPMI_PASSWORD
NODES="${NODES:-1 3 4 5 6 7 8 9}"
ACTION="${ACTION:-on}"
WAIT="${WAIT:-0}"
HEAD="${HEAD:-root@192.168.5.31}"
SLURM_WAIT="${SLURM_WAIT:-900}"
STAGGER="${STAGGER:-4}"

run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "+ $*" >&2; else "$@"; fi; }
ipmi(){ run ipmitool -I lanplus -H "$1" -U "$IPMI_USER" -E "${@:2}"; }
powerstate(){ ipmitool -I lanplus -H "$1" -U "$IPMI_USER" -E chassis power status 2>/dev/null | awk '{print $NF}'; }

for m in $NODES; do
  bmc="192.168.40.$((19 + m))"; node="kvm-node-$m"
  case "$ACTION" in
    status)
      printf '%-12s (BMC %s): %s\n' "$node" "$bmc" "$(powerstate "$bmc" || echo unreachable)" ;;
    off)
      echo "== $node ($bmc): power off ==" >&2; ipmi "$bmc" chassis power off ;;
    on|cycle)
      echo "== $node ($bmc): one-time PXE + ${ACTION} ==" >&2
      ipmi "$bmc" chassis bootdev pxe
      # 'power cycle' only works when already on; from off, 'power on'. ACTION=cycle forces a reboot.
      if [ "$ACTION" = "cycle" ] && [ "$(powerstate "$bmc")" = "on" ]; then
        ipmi "$bmc" chassis power cycle
      else
        ipmi "$bmc" chassis power on
      fi
      sleep "$STAGGER" ;;
    *) echo "unknown ACTION='$ACTION' (use on|off|status|cycle)" >&2; exit 2 ;;
  esac
done

case "$ACTION" in status|off) exit 0 ;; esac
if [ "$WAIT" != "1" ]; then
  echo "Powered on. Watch from the head: 'ssh $HEAD sinfo'." >&2
  exit 0
fi

echo "-- waiting for nodes to PXE-boot the image and reach idle in Slurm (poll sinfo on the head) --" >&2
deadline=$(( $(date +%s) + SLURM_WAIT ))
pending="$NODES"
while [ -n "$pending" ]; do
  still=""
  for m in $pending; do
    node="kvm-node-$m"
    st=$(ssh -o ConnectTimeout=5 "$HEAD" "sinfo -h -n $node -o '%T'" 2>/dev/null | tr -d '[:space:]')
    case "$st" in
      idle|mixed|allocated) echo "   $node: $st" >&2 ;;
      *) still="$still $m" ;;
    esac
  done
  pending="$(echo "$still" | xargs || true)"
  [ -z "$pending" ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "TIMEOUT: still not idle:$pending — check 'sinfo -N -l' / 'journalctl -u dnsmasq -f' on the head" >&2
    exit 1
  fi
  sleep 15
done
echo "All requested compute nodes are idle in Slurm." >&2
