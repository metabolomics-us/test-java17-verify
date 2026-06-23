#!/usr/bin/env bash
# install-head.sh — Phase 0a: install Rocky 9 on the head (kvm-node-12) from the workstation.
# The head BMC (192.168.40.31) is a Supermicro ATEN IPMI 2.0 BMC — NO Redfish. ipmitool
# cannot mount an ISO on it, so virtual media is attached via SMCIPMITool or the web iKVM;
# this script drives power + one-time boot and PRINTS the manual vmedia step.
#
# Run from the WORKSTATION (br40). Never stores credentials.
#   IPMI_USER=<user> IPMI_PASSWORD='...' ISO=/path/rocky9.iso ./bootstrap/install-head.sh
# Env: HEAD_BMC=192.168.40.31  DRY_RUN=1  SMCIPMITOOL=/opt/smcipmitool/SMCIPMITool
set -euo pipefail
HEAD_BMC="${HEAD_BMC:-192.168.40.31}"
: "${IPMI_USER:?set IPMI_USER}"; : "${IPMI_PASSWORD:?set IPMI_PASSWORD (never stored)}"
: "${ISO:?set ISO to the Rocky 9 ISO path/URL for virtual media}"
export IPMI_PASSWORD
run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "+ $*"; else "$@"; fi; }
ipmi(){ run ipmitool -I lanplus -H "$HEAD_BMC" -U "$IPMI_USER" -E "$@"; }

echo "== Phase 0a: head install via IPMI 2.0 (IPMI 2.0 only — Supermicro ATEN) ==" >&2
echo "Step 1 (manual — ipmitool cannot mount ISOs on this BMC):" >&2
echo "  Attach virtual media with SMCIPMITool:" >&2
echo "    ${SMCIPMITOOL:-SMCIPMITool} $HEAD_BMC \"$IPMI_USER\" '<pass>' wsiso mount \"$ISO\"" >&2
echo "  ...or via the web iKVM HTML5 console at https://$HEAD_BMC/ (Virtual Media > attach $ISO)." >&2
echo "  The boot consumes provision/kickstart/head-kvm-node-12.ks (its %pre MAC-guard refuses the wrong chassis)." >&2

ipmi chassis bootdev cdrom    # one-time boot to virtual CD (not persistent)
ipmi chassis power cycle
echo "Step 2: watch the install console (SOL): ipmitool -I lanplus -H $HEAD_BMC -U $IPMI_USER -E sol activate" >&2
echo "When the head is back: ssh root@128.120.143.172  (campus) / root@192.168.5.31 (fabric), then run bootstrap/handoff.sh" >&2
