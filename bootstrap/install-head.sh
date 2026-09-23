#!/usr/bin/env bash
# install-head.sh — Phase 0a: install Rocky 9 on the head (kvm-node-12) from the workstation.
#
# The head can't PXE-boot (it IS the PXE server) and its Supermicro ATEN BMC has no Redfish and
# cannot script virtual media, so the ISO is attached by hand (SMCIPMITool/iKVM). A *stock* Rocky
# ISO carries no kickstart, so anaconda would drop to the interactive graphical installer. This
# script makes the kickstart reachable so the install runs unattended, then sets one-time CD boot
# and power-cycles the head over IPMI.
#
# Kickstart delivery (two methods):
#   EMBED=0 (default) — serve the kickstart over HTTP on the cluster fabric; you append one
#                       `inst.ks=<url>` line at the GRUB menu. No extra tooling.
#   EMBED=1           — bake the kickstart into a copy of the ISO with `mkksiso` (needs lorax);
#                       fully unattended, no GRUB edit. Mount the generated *-ks.iso instead.
#
# Run from the WORKSTATION (needs VLAN 40 for IPMI + an IP on the head's install network). Never
# stores credentials.
#   IPMI_USER=<u> IPMI_PASSWORD='<p>' ISO=/path/Rocky-9.iso ./bootstrap/install-head.sh
# Env: HEAD_BMC=192.168.40.31  KS=<repo>/provision/kickstart/head-kvm-node-12.ks
#      KS_SERVE_IP=<auto: workstation 192.168.5.x>  KS_SERVE_PORT=8000  EMBED=0|1
#      DRY_RUN=1
# Virtual media: attach the ISO via the web iKVM at https://<HEAD_BMC>/
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
HEAD_BMC="${HEAD_BMC:-192.168.40.31}"
: "${IPMI_USER:?set IPMI_USER}"; : "${IPMI_PASSWORD:?set IPMI_PASSWORD (never stored)}"
: "${ISO:?set ISO to the Rocky 9 ISO path}"
KS="${KS:-$REPO/provision/kickstart/head-kvm-node-12.ks}"
KS_SERVE_PORT="${KS_SERVE_PORT:-8000}"
EMBED="${EMBED:-0}"
export IPMI_PASSWORD
run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "+ $*"; else "$@"; fi; }
ipmi(){ run ipmitool -I lanplus -H "$HEAD_BMC" -U "$IPMI_USER" -E "$@"; }

if [ "${DRY_RUN:-0}" != "1" ]; then
  [ -f "$KS" ]  || { echo "FATAL: kickstart not found: $KS" >&2; exit 1; }
  [ -f "$ISO" ] || { echo "FATAL: ISO not found: $ISO" >&2; exit 1; }
fi

echo "== Phase 0a: head install via IPMI 2.0 (Supermicro ATEN BMC) ==" >&2
BOOT_ISO="$ISO"

if [ "$EMBED" = "1" ]; then
  command -v mkksiso >/dev/null || { echo "FATAL: EMBED=1 needs mkksiso (dnf install lorax)" >&2; exit 1; }
  BOOT_ISO="${ISO%.iso}-ks-kvm-node-12.iso"
  echo "Embedding kickstart into $BOOT_ISO via mkksiso ..." >&2
  run mkksiso "$KS" "$ISO" "$BOOT_ISO"
  echo "Kickstart is baked in — the install runs UNATTENDED, no GRUB edit needed." >&2
else
  # The head reaches the workstation over the .5 fabric during install; serve the ks there.
  KS_SERVE_IP="${KS_SERVE_IP:-$(ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 \
                 | grep -E '^192\.168\.5\.' | head -1 || true)}"
  if [ -z "${KS_SERVE_IP:-}" ]; then
    [ "${DRY_RUN:-0}" = "1" ] && KS_SERVE_IP="192.168.5.DRY_RUN" || \
      { echo "FATAL: no 192.168.5.x IP on this host; set KS_SERVE_IP to a workstation IP the head can reach during install" >&2; exit 1; }
  fi
  KS_DIR="$(dirname "$KS")"; KS_NAME="$(basename "$KS")"
  KS_URL="http://$KS_SERVE_IP:$KS_SERVE_PORT/$KS_NAME"
  if [ "${DRY_RUN:-0}" != "1" ]; then
    pkill -f "http.server $KS_SERVE_PORT --bind $KS_SERVE_IP" 2>/dev/null || true
    nohup bash -c "cd '$KS_DIR' && exec python3 -m http.server '$KS_SERVE_PORT' --bind '$KS_SERVE_IP'" \
      >/tmp/head-ks-http.log 2>&1 & disown
    echo "Serving kickstart at $KS_URL  (http server pid $!, log /tmp/head-ks-http.log)" >&2
  else
    echo "+ would serve $KS_URL" >&2
  fi
  echo "" >&2
  echo "AT THE GRUB MENU: highlight 'Install Rocky Linux 9', press 'e', append to the linux line:" >&2
  echo "    inst.ks=$KS_URL ip=dhcp" >&2
  echo "then Ctrl-X to boot. anaconda fetches the kickstart and installs unattended." >&2
  echo "(Stop the server when the install starts fetching packages: pkill -f 'http.server $KS_SERVE_PORT')" >&2
fi

echo "" >&2
echo "Step 1 (manual — this ATEN BMC can't script virtual media): attach the ISO as a virtual CD:" >&2
echo "  Open https://$HEAD_BMC/ → Remote Control → iKVM/HTML5 → Virtual Media → CD-ROM Image" >&2
echo "  and attach: $BOOT_ISO" >&2
echo "  The kickstart %pre MAC-guard refuses the wrong chassis before any disk wipe." >&2

ipmi chassis bootdev cdrom    # one-time boot to the virtual CD (not persistent)
ipmi chassis power cycle
echo "Step 2: watch the install (SOL): ipmitool -I lanplus -H $HEAD_BMC -U $IPMI_USER -E sol activate" >&2
echo "When the head is back: ssh root@128.120.143.172 (campus) / root@192.168.5.31 (fabric), then run bootstrap/handoff.sh" >&2
