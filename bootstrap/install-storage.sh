#!/usr/bin/env bash
# install-storage.sh — PXE-install the BeeGFS storage nodes from bare metal, loop-safe and
# identical for every node (no dependence on per-node BIOS boot order).
#
# Run from the WORKSTATION (VLAN 40 for IPMI). Prereq: the head is converged AND the storage nodes
# are ARMED for install — pxe_install=true in inventory, kickstarts rendered, dnsmasq ksinstall
# tags live (on the head: `ansible-playbook render-kickstarts.yml` then `site.yml --tags head`).
#
# Per node, deterministically:
#   1. one-time PXE + power cycle  → the kickstart installs, then POWERS OFF (ks ends in `poweroff`)
#   2. poll IPMI power until OFF    → install finished (a powered-off node can never PXE-loop)
#   3. set BMC disk-first (persistent) + power ON  → boots the freshly installed OS
#   4. wait for the node on the fabric
# Never stores credentials.
#   IPMI_USER=<u> IPMI_PASSWORD='<p>' ./bootstrap/install-storage.sh             # all storage nodes
#   IPMI_USER=<u> IPMI_PASSWORD='<p>' NODES="11" ./bootstrap/install-storage.sh  # just kvm-node-11
# Env: NODES="10 11"  INSTALL_WAIT=1800 (max s for an install)  DRY_RUN=1
set -euo pipefail
: "${IPMI_USER:?set IPMI_USER}"; : "${IPMI_PASSWORD:?set IPMI_PASSWORD (never stored)}"
export IPMI_PASSWORD
NODES="${NODES:-10 11}"
INSTALL_WAIT="${INSTALL_WAIT:-1800}"
run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "+ $*"; else "$@"; fi; }
ipmi(){ run ipmitool -I lanplus -H "$1" -U "$IPMI_USER" -E "${@:2}"; }
powerstate(){ ipmitool -I lanplus -H "$1" -U "$IPMI_USER" -E chassis power status 2>/dev/null | awk '{print $NF}'; }

for m in $NODES; do
  bmc="192.168.40.$((19 + m))"; fab="192.168.5.$((19 + m))"; node="kvm-node-$m"
  echo "== $node  (BMC $bmc, fabric $fab) ==" >&2

  echo "-- step 1: one-time PXE, then boot into it (kickstart installs, then powers off) --" >&2
  ipmi "$bmc" chassis bootdev pxe
  # Boot into PXE whether the node is currently on or off — 'power cycle' is unreliable when off.
  if [ "$(powerstate "$bmc" 2>/dev/null)" = "on" ]; then
    ipmi "$bmc" chassis power cycle
  else
    ipmi "$bmc" chassis power on
  fi

  echo "-- step 2: wait for the install to finish (node powers itself off) --" >&2
  if [ "${DRY_RUN:-0}" != "1" ]; then
    deadline=$(( $(date +%s) + INSTALL_WAIT ))
    until [ "$(powerstate "$bmc")" = "off" ]; do
      [ "$(date +%s)" -ge "$deadline" ] && { echo "TIMEOUT: $node never powered off — check SOL" >&2; exit 1; }
      sleep 20
    done
    echo "   $node powered off — install complete" >&2
  fi

  echo "-- step 3: BMC disk-first (persistent) + power on --" >&2
  ipmi "$bmc" chassis bootdev disk options=persistent
  ipmi "$bmc" chassis power on

  echo "-- step 4: wait for $node on the fabric --" >&2
  if [ "${DRY_RUN:-0}" != "1" ]; then
    for _ in $(seq 1 60); do
      ping -c1 -W2 "$fab" >/dev/null 2>&1 && { echo "   $node responding on $fab" >&2; break; }
      sleep 10
    done
  fi
done
echo "Storage node(s) installed + booted from disk. Next (on the head):" >&2
echo "  1. Disarm: sed -i -E 's/ pxe_install=true//' inventory/hosts.ini" >&2
echo "  2. Verify: ansible storage -m ping" >&2
echo "  3. Full converge: ansible-playbook site.yml -e storage_wipe=true" >&2
echo "See tutorial step 04 section 0, step 6." >&2
