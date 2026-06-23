#!/usr/bin/env bash
#
# test-ww-register-nodes.sh — offline tests for ww-register-nodes.sh (DRY_RUN).
# Covers: wwctl command shape, IP rule (19+N), stateful-node exclusion,
# MAC-less node skip, per-model ignition disk layout, gateway requirement,
# and quoted CSV fields containing commas (multi-IP NICs).
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' unexpectedly found in $3"; fail=1
  else echo "  ok: $1"; fi; }

# fixture: same columns as inventory/macs.csv
cat > "$TMP/macs.csv" <<'EOF'
"node","nic","pxe_mac","runtime_mac","state","speed","ipv4","proposed_provisioning","notes"
"kvm-node-1","ens2f0","78:e3:b5:f5:27:f0","78:e3:b5:f5:27:f0","up","10000Mb","192.168.5.20/24,10.0.0.5/24","yes","multi-IP, field has commas"
"kvm-node-1","ens2f1","78:e3:b5:f5:27:f4","78:e3:b5:f5:27:f4","down","-1Mb","","no",""
"kvm-node-7","","","","","","","no","unreachable — collect when node returns"
"kvm-node-9","enp7s0f0","00:25:90:4f:51:0c","aa:04:45:88:8e:aa","up","1000Mb","","yes","confirm against BIOS PXE port"
"kvm-node-10","eno2","0c:c4:7a:78:a0:03","0c:c4:7a:78:a0:03","up","100Mb","192.168.5.29/24","yes",""
"kvm-node-12","eno2","0c:c4:7a:6b:70:db","0c:c4:7a:6b:70:db","up","1000Mb","192.168.5.31/24","yes",""
EOF

echo "running ww-register-nodes.sh (dry run)..."
CSV="$TMP/macs.csv" GATEWAY=192.168.5.1 DRY_RUN=1 "$DIR/ww-register-nodes.sh" > "$TMP/out.txt" 2>"$TMP/err.txt" \
  || { echo "FAIL: exited non-zero"; cat "$TMP/err.txt"; exit 1; }
OUT="$TMP/out.txt"

check "node-1 added with IP from 19+N rule" 'wwctl node add kvm-node-1 .*--ipaddr 192\.168\.5\.20' "$OUT"
check "node-1 uses PXE MAC and netdev" '--hwaddr 78:e3:b5:f5:27:f0 --netdev ens2f0' "$OUT"
check "node-1 NIC tagged dhcp (runtime DHCP via overlay)" 'wwctl node set kvm-node-1 .*--nettagadd dhcp=true' "$OUT"
check "gateway and netmask present" '--gateway 192\.168\.5\.1' "$OUT"
check "default profile bound to image" 'wwctl profile set .*--image rocky9' "$OUT"
check "node-9 added on enp7s0f0 with derived .28" 'wwctl node add kvm-node-9 .*--ipaddr 192\.168\.5\.28 .*--netdev enp7s0f0' "$OUT"
check "G7 ignition: swap+scratch on nvme0n1" 'wwctl node set kvm-node-1 .*--diskname /dev/nvme0n1' "$OUT"
check "node-9 scratch on stable WWN (2TB) at /localscratch" 'wwctl node set kvm-node-9 .*--diskname /dev/disk/by-id/wwn-0x5002538e9970fcac .*--fspath /localscratch$' "$OUT"
check "node-9 swap+scratch2 on stable WWN (250GB)" 'wwctl node set kvm-node-9 .*--diskname /dev/disk/by-id/wwn-0x50025388a08b0744' "$OUT"
check "node-9 scratch2 at /localscratch2" 'wwctl node set kvm-node-9 .*--partname scratch2 .*--fspath /localscratch2' "$OUT"
check "G7 scratch at /localscratch" 'wwctl node set kvm-node-1 .*--fsname scratch .*--fspath /localscratch --fswipe' "$OUT"
check "installs repo DHCP NetworkManager overlay into site dir" 'cp -aT provision/warewulf/overlays/NetworkManager' "$OUT"
check_not "no legacy nested /scratch/local fspath" '--fspath /scratch/local' "$OUT"
check_not "node-9 does not address disks by unstable /dev/sdX" 'kvm-node-9 .*--diskname /dev/sd' "$OUT"
check_not "storage node-10 never registered" 'wwctl node add kvm-node-10' "$OUT"
check_not "head node-12 never registered" 'wwctl node add kvm-node-12' "$OUT"
check_not "MAC-less node-7 not registered" 'wwctl node add kvm-node-7' "$OUT"
check "node-7 skip is reported" 'kvm-node-7.*skip' "$TMP/err.txt"
check_not "non-proposed NIC rows ignored" 'ens2f1' "$OUT"
check_not "multi-IP comma not leaked into wwctl args" '10\.0\.0\.5' "$OUT"

# gateway is mandatory
if CSV="$TMP/macs.csv" DRY_RUN=1 "$DIR/ww-register-nodes.sh" >/dev/null 2>&1; then
  echo "  FAIL: missing GATEWAY did not error"; fail=1
else echo "  ok: missing GATEWAY errors out"; fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
