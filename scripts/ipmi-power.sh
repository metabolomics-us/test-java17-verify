#!/usr/bin/env bash
#
# ipmi-power.sh — bulk IPMI power control for compute nodes.
# Run from the head once bmc_head_iface is configured (its leg on VLAN 40), otherwise from the
# VLAN 40 workstation: either way the host needs access to the 192.168.40.x BMC network.
#
# BMC addressing: node N -> 192.168.40.(19+N)   e.g. kvm-node-1 -> 192.168.40.20
#
# Usage:
#   IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh <command> [node ...]
#
# Commands:  reset | on | off | cycle | status
# Nodes:     kvm-node-1  or  1  (bare number also accepted)
#            defaults to all compute nodes: 1 3 4 5 6 7 8 9
#
# Env:
#   IPMI_USER=<bmc-user>     (required unless /etc/fiehnlab/bmc-admin supplies it)
#   IPMI_PASSWORD=...        (prompted if not set; never stored)
#   BMC_CREDENTIAL_FILE=...  (default /etc/fiehnlab/bmc-admin, deployed on the head by the bmc
#                             role; sourced only for IPMI_USER/IPMI_PASSWORD the env leaves unset)
#   DRY_RUN=1                (print ipmitool commands without running them)
#
# Examples:
#   IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh reset          # reset all nodes
#   IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh status 1 3 9   # status for node-1,3,9
#   IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh on             # power on all nodes
set -euo pipefail

# The head's root-only credential file fills in whatever the environment leaves unset;
# the environment always wins. The file's IPMI_USER/IPMI_PASSWORD are the COMPUTE BMC credentials
# (these scripts only talk to compute BMCs); its IPMI_ADMIN_PASSWORD (head/storage) is not read.
BMC_CREDENTIAL_FILE="${BMC_CREDENTIAL_FILE:-/etc/fiehnlab/bmc-admin}"
# Parsed with sed, never `.`-sourced: the file is data, and sourcing it would run whatever
# a tampered root file contained inside a script that holds the BMC password.
cred_get(){ sed -n "s/^$1='\\(.*\\)'\$/\\1/p" "$BMC_CREDENTIAL_FILE" | head -n1; }
if [ -r "$BMC_CREDENTIAL_FILE" ]; then
  [ -n "${IPMI_USER:-}" ] || IPMI_USER="$(cred_get IPMI_USER)"
  [ -n "${IPMI_PASSWORD:-}" ] || IPMI_PASSWORD="$(cred_get IPMI_PASSWORD)"
fi
: "${IPMI_USER:?set IPMI_USER (or deploy $BMC_CREDENTIAL_FILE with the bmc role)}"
DRY_RUN="${DRY_RUN:-0}"
DEFAULT_NODES=(1 3 4 5 6 7 8 9)

die(){ echo "ERROR: $*" >&2; exit 1; }

# Parse command
CMD="${1:-}"; shift || true
[ -n "$CMD" ] || die "Usage: $0 <reset|on|off|cycle|status> [node ...]"
case "$CMD" in reset|on|off|cycle|status) ;; *) die "Unknown command '$CMD' (use reset|on|off|cycle|status)";; esac

# Parse node list
NODES=()
for arg in "$@"; do
  n="${arg#kvm-node-}"   # strip prefix if given
  [[ "$n" =~ ^[0-9]+$ ]] || die "Bad node spec '$arg' — use a number or kvm-node-N"
  NODES+=("$n")
done
[ ${#NODES[@]} -gt 0 ] || NODES=("${DEFAULT_NODES[@]}")

# Prompt for password if not in env (never store it)
if [ -z "${IPMI_PASSWORD:-}" ]; then
  read -rsp "IPMI password for ${IPMI_USER}: " IPMI_PASSWORD; echo
fi
export IPMI_PASSWORD

run(){ if [ "$DRY_RUN" = "1" ]; then echo "DRY: $*"; else "$@"; fi; }

# Map IPMI command word
case "$CMD" in
  reset)  IPMI_CMD="chassis power reset" ;;
  on)     IPMI_CMD="chassis power on"    ;;
  off)    IPMI_CMD="chassis power off"   ;;
  cycle)  IPMI_CMD="chassis power cycle" ;;
  status) IPMI_CMD="chassis power status";;
esac

FAIL=0
for n in "${NODES[@]}"; do
  bmc="192.168.40.$((19 + n))"
  printf "%-14s (%s)  " "kvm-node-${n}" "$bmc"
  if [ "$DRY_RUN" = "1" ]; then
    echo "DRY: ipmitool -I lanplus -H $bmc -U $IPMI_USER -E $IPMI_CMD"
  else
    # node-6 iLO sometimes needs a retry
    out=$(ipmitool -I lanplus -H "$bmc" -U "$IPMI_USER" -E $IPMI_CMD 2>&1) \
      || out=$(ipmitool -I lanplus -H "$bmc" -U "$IPMI_USER" -E $IPMI_CMD 2>&1) \
      || { echo "FAILED: $out"; FAIL=$((FAIL+1)); continue; }
    echo "$out"
  fi
done

[ "$FAIL" -eq 0 ] || { echo "${FAIL} node(s) failed" >&2; exit 1; }
