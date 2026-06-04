#!/usr/bin/env bash
#
# test-extract-macs.sh — tests for extract-macs.sh against a fixture CSV.
# Covers: subnet-IP NIC selection, perm-MAC preference, bond fallback,
# unreachable nodes, and degraded-link warnings.
#
# Usage: ./scripts/test-extract-macs.sh
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ # check <desc> <grep-pattern> <file>
  if grep -qE "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi
}
check_not(){ # check_not <desc> <grep-pattern> <file>
  if grep -qE "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' unexpectedly found in $3"; fail=1
  else echo "  ok: $1"; fi
}

# --- fixture: same columns as collect-inventory.sh writes -------------------
cat > "$TMP/nodes.csv" <<'EOF'
node,reachable,fqdn,vendor,model,cpu_model,sockets,cores_per_socket,threads_per_core,logical_cpus,mem_gb,disk_count,disks,raid,default_nic,nics,has_10g,net_hw,os,kernel
"test-g7","yes","test-g7.example","HP","DL360 G7","X5650","2","6","2","24","63","2","","","ens2f0","enp0decoy=aa:aa:aa:aa:aa:99(up,1000Mb,192.168.50.5/24) enp3s0f0=0e:a9:04:e8:64:b8/perm=44:1e:a1:5a:08:d4(up,1000Mb,none) ens2f0=78:e3:b5:f5:27:f0(up,10000Mb,192.168.5.20/24) ens2f1=78:e3:b5:f5:27:f4(down,-1Mb,none) ","yes","","Ubuntu","4.15"
"test-bond","yes","test-bond.example","Supermicro","X9","E5-2630","2","6","2","24","252","4","","","bond0","enp2s0=00:1b:21:bf:02:7c(down,-1Mb,none) enp7s0f0=aa:04:45:88:8e:aa/perm=00:25:90:4f:51:0c(up,1000Mb,none) enp7s0f1=aa:04:45:88:8e:aa/perm=00:25:90:4f:51:0d(up,1000Mb,none) ","yes","","Ubuntu","4.15"
"test-down","no",,,,,,,,,,,,,,,,,,
"test-slow","yes","test-slow.example","SM","R308","E5-2620","2","8","2","32","126","2","","","eno2","eno1=0c:c4:7a:78:a0:02(down,-1Mb,none) eno2=0c:c4:7a:78:a0:03(up,100Mb,192.168.5.29/24) ","yes","","Ubuntu","4.15"
"test-noet","yes","test-noet.example","HP","DL360 G7","X5650","2","6","2","24","63","2","","","eth0","NO_ETHTOOL eth0=aa:bb:cc:dd:ee:01(up,1000Mb,192.168.5.60/24) ","yes","","Ubuntu","4.15"
EOF

echo "running extract-macs.sh on fixture..."
CSV="$TMP/nodes.csv" OUTDIR="$TMP/out" "$DIR/extract-macs.sh" >/dev/null || { echo "FAIL: extract-macs.sh exited non-zero"; exit 1; }
MCSV="$TMP/out/macs.csv"; MMD="$TMP/out/macs.md"
[ -f "$MCSV" ] || { echo "FAIL: $MCSV not written"; exit 1; }
[ -f "$MMD" ]  || { echo "FAIL: $MMD not written"; exit 1; }

echo "macs.csv:"
# 1. subnet-IP NIC wins, even when not the only UP NIC
check "g7 proposes ens2f0 (subnet IP)" '^"test-g7","ens2f0","78:e3:b5:f5:27:f0".*"yes"' "$MCSV"
check_not "g7 does not propose 1G NIC" '^"test-g7","enp3s0f0".*"yes"' "$MCSV"
# 2. PXE MAC prefers permanent (burned-in) over runtime
check "bond slave row uses perm MAC as pxe_mac" '^"test-bond","enp7s0f0","00:25:90:4f:51:0c"' "$MCSV"
# 3. bond fallback: first UP physical NIC proposed, flagged as guess
check "bond node proposes first UP slave" '^"test-bond","enp7s0f0".*"yes"' "$MCSV"
check "bond fallback is flagged" '"test-bond".*confirm' "$MCSV"
# 4. all physical NICs present (one row each), not just proposed
check "non-proposed NICs also listed" '^"test-g7","ens2f1","78:e3:b5:f5:27:f4"' "$MCSV"
# 5. unreachable node present with empty MAC
check "unreachable node row exists" '^"test-down","","".*unreachable' "$MCSV"
# 6. degraded link flagged
check "100Mb link warned" '"test-slow".*100Mb link' "$MCSV"
# 7. decoy subnet (192.168.50.x) never matches 192.168.5.
check_not "decoy 192.168.50.x NIC not proposed" '^"test-g7","enp0decoy".*"yes"' "$MCSV"
# 8. NO_ETHTOOL marker surfaces as a node warning
check "no-ethtool node flagged" '"test-noet".*no ethtool' "$MCSV"

# 9. PROV_SUBNET without trailing dot is normalized (same selections)
CSV="$TMP/nodes.csv" OUTDIR="$TMP/out2" PROV_SUBNET=192.168.5 "$DIR/extract-macs.sh" >/dev/null \
  || { echo "FAIL: extract-macs.sh (no-dot subnet) exited non-zero"; exit 1; }
check "no-dot subnet still proposes ens2f0" '^"test-g7","ens2f0".*"yes"' "$TMP/out2/macs.csv"
check_not "no-dot subnet does not propose decoy" '^"test-g7","enp0decoy".*"yes"' "$TMP/out2/macs.csv"

echo "macs.md:"
check "md has g7 proposed row" '\| test-g7 \| ens2f0 \| `78:e3:b5:f5:27:f0`' "$MMD"
check "md warns on slow link" 'test-slow.*100Mb' "$MMD"
check "md flags bond guess" 'test-bond.*confirm' "$MMD"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
