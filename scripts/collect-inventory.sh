#!/usr/bin/env bash
#
# collect-inventory.sh — gather hardware facts from every node in nodes.txt
# over SSH, with near-zero dependencies on the remote nodes (coreutils,
# lscpu, lsblk, ip — present on any Linux, including the current Ubuntu 18.04).
# Soft dependency: ethtool (for permanent/burned-in MACs — needed for PXE
# mapping of bond/bridge-enslaved NICs). If absent, the nics fact carries a
# NO_ETHTOOL marker and falls back to runtime MACs.
#
# Produces:
#   inventory/nodes.csv        one row per node (machine-readable)
#   inventory/nodes.md         pretty Markdown table
#   inventory/raw/<node>.log   full lscpu/lsblk/ip/free dumps for reference
#
# Usage:
#   ./scripts/collect-inventory.sh
#
# Override via env if needed:
#   SSH_USER=diego  NODES_FILE=nodes.txt  OUTDIR=inventory \
#   SSH_OPTS="-o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o BatchMode=yes" \
#   ./scripts/collect-inventory.sh
#
# Password auth (no keys): PASSWORD_AUTH=1 SSH_PASSWORD='...' ./scripts/collect-inventory.sh
set -uo pipefail

NODES_FILE="${NODES_FILE:-nodes.txt}"
SSH_USER="${SSH_USER:-$USER}"
SSH_OPTS="${SSH_OPTS:--o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o BatchMode=yes}"
OUTDIR="${OUTDIR:-inventory}"
PASSWORD_AUTH="${PASSWORD_AUTH:-0}"
DOMAIN="${DOMAIN:-server.fiehnlab.ucdavis.edu}"   # FQDN fallback if short name doesn't resolve

# Resolve a node name: prefer the short name, fall back to <node>.<DOMAIN>.
resolve_host(){
  if getent hosts "$1" >/dev/null 2>&1; then echo "$1"
  elif [ -n "$DOMAIN" ] && getent hosts "$1.$DOMAIN" >/dev/null 2>&1; then echo "$1.$DOMAIN"
  else echo "$1"; fi
}

# --- remote collector: prints "key<TAB>value" lines, one per fact ----------
read -r -d '' REMOTE <<'EOS'
set -u
emit(){ printf '%s\t%s\n' "$1" "$2"; }
emit fqdn        "$(hostname -f 2>/dev/null || hostname)"
emit vendor      "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)"
emit model       "$(cat /sys/class/dmi/id/product_name 2>/dev/null)"
emit cpu_model   "$(lscpu | sed -n 's/^Model name:[[:space:]]*//p' | head -1)"
emit sockets     "$(lscpu | sed -n 's/^Socket(s):[[:space:]]*//p')"
emit cores_per_socket "$(lscpu | sed -n 's/^Core(s) per socket:[[:space:]]*//p')"
emit threads_per_core "$(lscpu | sed -n 's/^Thread(s) per core:[[:space:]]*//p')"
emit logical_cpus "$(nproc --all 2>/dev/null)"
emit mem_gb      "$(awk '/MemTotal/{printf "%.0f",$2/1024/1024}' /proc/meminfo)"
emit disk_count  "$(lsblk -dn -o TYPE 2>/dev/null | grep -c '^disk')"
emit disks       "$(lsblk -dn -o NAME,SIZE,ROTA,MODEL,TYPE 2>/dev/null | awk '$NF=="disk"{rot=($3==1?"HDD":"SSD"); m=""; for(i=4;i<NF;i++)m=m""$i" "; gsub(/ +$/,"",m); printf "%s:%s:%s:%s; ",$1,$2,rot,m}')"
emit raid        "$(lspci 2>/dev/null | grep -iE 'raid|megaraid|smart array|perc' | sed 's/^[^:]*: //' | paste -sd'; ' -)"
emit default_nic "$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
nics=""
command -v ethtool >/dev/null 2>&1 || nics="NO_ETHTOOL "   # perm MACs unavailable — see extract-macs.sh
for n in /sys/class/net/*; do
  dev=${n##*/}; [ "$dev" = "lo" ] && continue
  [ -e "$n/device" ] || continue   # skip virtual (bridges/veth) — physical NICs only
  mac=$(cat "$n/address" 2>/dev/null)
  pmac=$(ethtool -P "$dev" 2>/dev/null | sed -n 's/.*: //p')   # permanent (burned-in) MAC
  extra=""; [ -n "$pmac" ] && [ "$pmac" != "$mac" ] && extra="/perm=$pmac"
  st=$(cat "$n/operstate" 2>/dev/null)
  sp=$(cat "$n/speed" 2>/dev/null); [ -n "$sp" ] && sp="${sp}Mb" || sp="?"
  ip4=$(ip -4 -o addr show dev "$dev" 2>/dev/null | awk '{print $4}' | paste -sd, -)
  nics="${nics}${dev}=${mac}${extra}(${st},${sp},${ip4:-none}) "
done
emit nics "$nics"
# NIC *capability* from lspci (catches 10G cards that are installed but not cabled/up)
emit has_10g "$(lspci 2>/dev/null | grep -iE 'ethernet|network' | grep -iqE 'X520|X540|X550|82599|NX3031|10-Gigabit|10G|ConnectX|Mellanox' && echo yes || echo no)"
emit net_hw "$(lspci 2>/dev/null | grep -iE '(ethernet|network) controller' | sed -E 's/^[0-9a-f:.]+ (Ethernet|Network) controller: //I' | sort | uniq -c | sed 's/^ *//' | paste -sd'; ' -)"
emit os      "$(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME")"
emit kernel  "$(uname -r)"
# --- raw dumps (after a marker so the parser can split) ---
echo '###RAW###'
echo '--- lscpu ---';            lscpu 2>&1
echo '--- free -h ---';          free -h 2>&1
echo '--- lsblk ---';            lsblk -o NAME,SIZE,ROTA,TYPE,MOUNTPOINT,MODEL 2>&1
echo '--- ip -br link ---';      ip -br link 2>&1
echo '--- ip -br addr ---';      ip -br addr 2>&1
echo '--- lspci (storage/net) ---'; lspci 2>/dev/null | grep -iE 'raid|ethernet|network|sas|sata' 2>&1
EOS

mkdir -p "$OUTDIR/raw"
CSV="$OUTDIR/nodes.csv"
MD="$OUTDIR/nodes.md"

cols="node,reachable,fqdn,vendor,model,cpu_model,sockets,cores_per_socket,threads_per_core,logical_cpus,mem_gb,disk_count,disks,raid,default_nic,nics,has_10g,net_hw,os,kernel"
echo "$cols" > "$CSV"
ncols=$(awk -F, '{print NF}' <<<"$cols")
empty_tail=$(printf ',%.0s' $(seq 1 $((ncols-2))))   # commas for every column after node,reachable
{
  echo "# Node Hardware Inventory"
  echo
  echo "_Collected $(date -u '+%Y-%m-%d %H:%M UTC') by collect-inventory.sh_"
  echo
  echo "| Node | Reachable | Model | CPU | Sockets×Cores×Threads | Logical | RAM (GB) | Disks | RAID | 10G? | NICs (hardware) | Default NIC | OS |"
  echo "|------|-----------|-------|-----|-----------------------|---------|----------|-------|------|------|-----------------|-------------|-----|"
} > "$MD"

ssh_run() {
  local host="$1"
  if [ "$PASSWORD_AUTH" = "1" ]; then
    # sshpass -e reads the password from $SSHPASS — keeps it out of `ps`/cmdline
    SSHPASS="${SSH_PASSWORD:-}" sshpass -e ssh $SSH_OPTS "${SSH_USER}@${host}" 'bash -s'
  else
    ssh $SSH_OPTS "${SSH_USER}@${host}" 'bash -s'
  fi
}

csv_escape() { printf '%s' "$1" | sed 's/"/""/g'; }

while IFS= read -r node || [ -n "$node" ]; do
  node="$(printf '%s' "$node" | tr -d '[:space:]')"
  [ -z "$node" ] && continue
  case "$node" in \#*) continue ;; esac
  printf '→ %-14s ' "$node"
  target="$(resolve_host "$node")"

  out="$(printf '%s' "$REMOTE" | ssh_run "$target" 2>"$OUTDIR/raw/${node}.err")"
  rc=$?

  if [ $rc -ne 0 ] || [ -z "$out" ]; then
    echo "UNREACHABLE (rc=$rc) — see $OUTDIR/raw/${node}.err"
    echo "\"$node\",no${empty_tail}" >> "$CSV"
    echo "| $node | ❌ | | | | | | | | | | | |" >> "$MD"
    continue
  fi

  facts="${out%%###RAW###*}"
  raw="${out#*###RAW###}"
  printf '%s\n' "$raw" > "$OUTDIR/raw/${node}.log"

  get(){ printf '%s' "$facts" | awk -F'\t' -v k="$1" '$1==k{ sub(/^[^\t]*\t/,""); print; exit }'; }
  fqdn=$(get fqdn); vendor=$(get vendor); model=$(get model)
  cpu=$(get cpu_model); sock=$(get sockets); cps=$(get cores_per_socket)
  tpc=$(get threads_per_core); lcpu=$(get logical_cpus); mem=$(get mem_gb)
  dcount=$(get disk_count); disks=$(get disks); raid=$(get raid)
  dnic=$(get default_nic); nics=$(get nics); h10=$(get has_10g); nethw=$(get net_hw)
  os=$(get os); kern=$(get kernel)

  printf '"%s","yes","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s","%s"\n' \
    "$(csv_escape "$node")" "$(csv_escape "$fqdn")" "$(csv_escape "$vendor")" "$(csv_escape "$model")" \
    "$(csv_escape "$cpu")" "$(csv_escape "$sock")" "$(csv_escape "$cps")" "$(csv_escape "$tpc")" \
    "$(csv_escape "$lcpu")" "$(csv_escape "$mem")" "$(csv_escape "$dcount")" "$(csv_escape "$disks")" \
    "$(csv_escape "$raid")" "$(csv_escape "$dnic")" "$(csv_escape "$nics")" "$(csv_escape "$h10")" \
    "$(csv_escape "$nethw")" "$(csv_escape "$os")" "$(csv_escape "$kern")" >> "$CSV"

  h10disp=$([ "$h10" = "yes" ] && echo "✅ 10G" || echo "1G only")
  echo "| $node | ✅ | ${vendor} ${model} | ${cpu} | ${sock}×${cps}×${tpc} | ${lcpu} | ${mem} | ${dcount} (${disks}) | ${raid:-—} | ${h10disp} | ${nethw} | ${dnic} | ${os} |" >> "$MD"
  echo "OK — ${lcpu} cpu, ${mem}GB, ${dcount} disk(s)"
done < "$NODES_FILE"

echo
echo "Wrote:"
echo "  $CSV"
echo "  $MD"
echo "  $OUTDIR/raw/<node>.log  (per-node detail)"
