#!/usr/bin/env bash
#
# ww-register-nodes.sh — register compute nodes in Warewulf from inventory/macs.csv
# (proposed_provisioning=yes rows). Stateful nodes (head + storage) are excluded.
# IP rule (spec §5.2): kvm-node-N -> 192.168.5.(19+N).
# Ignition disk layout per model:
#   G7 (nodes 1,3,4,5,6,8) : /dev/nvme0n1 -> p1 swap 16GiB, p2 scratch (rest) ext4 /localscratch
#   kvm-node-9 (fat)       : 2TB -> scratch ext4 /localscratch; 250GB -> swap 16GiB + scratch2 ext4 /localscratch2
# G7 swap + scratch filesystems are WIPED on every boot (--fswipe / Ignition WipeFilesystem):
# both are ephemeral, and a stale on-disk fs would otherwise fail Ignition's disk stage and
# leave /localscratch unmounted. node-9's filesystems are NOT wiped (persistent).
#
# Usage (on the head node):
#   GATEWAY=<cluster gw> ./scripts/ww-register-nodes.sh
# Env: CSV=inventory/macs.csv  EXCLUDE="kvm-node-10 kvm-node-11 kvm-node-12"
#      IMAGE=rocky9  DRY_RUN=1 (print wwctl commands instead of executing)
# Idempotent: an already-registered node is skipped on the `add` (the `set` steps still reapply
# config), so re-running — including a head re-converge — is safe. To change a node's PXE MAC,
# `wwctl node delete <name>` first (or use playbooks/add-compute.yml).
set -euo pipefail

CSV="${CSV:-inventory/macs.csv}"
EXCLUDE="${EXCLUDE:-kvm-node-10 kvm-node-11 kvm-node-12}"
IMAGE="${IMAGE:-rocky9}"
NETMASK="${NETMASK:-255.255.255.0}"
: "${GATEWAY:?set GATEWAY to the 192.168.5.0/24 default gateway (preflight runbook)}"

run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "$@"; else "$@"; fi; }

run wwctl profile set --yes default --image "$IMAGE"   # --container is a removed alias in WW 4.7

# Parse with a real CSV reader — quoted fields may contain commas (multi-IP
# NICs, notes). Same approach as extract-macs.sh. Emits one TAB-separated
# "node nic pxe_mac" line per usable proposed row; warns for nodes without one.
parse_csv(){ python3 - "$1" <<'EOF'
import csv, sys
nodes, proposed = [], {}
with open(sys.argv[1]) as f:
    for row in csv.DictReader(f):
        if row['node'] not in nodes:
            nodes.append(row['node'])
        if row['proposed_provisioning'] == 'yes' and row['pxe_mac']:
            proposed[row['node']] = (row['nic'], row['pxe_mac'])
for n in nodes:
    if n in proposed:
        print(f"{n}\t{proposed[n][0]}\t{proposed[n][1]}")
    else:
        print(f"WARN: {n} has no usable PXE MAC — skip", file=sys.stderr)
EOF
}

mapfile -t rows < <(parse_csv "$CSV")
for line in "${rows[@]}"; do
  IFS=$'\t' read -r node nic pxe_mac <<< "$line"
  case " $EXCLUDE " in *" $node "*) continue ;; esac

  n=${node##*-}
  [[ $n =~ ^[0-9]+$ ]] || { echo "WARN: cannot derive IP for $node — unexpected name format" >&2; continue; }
  ip="192.168.5.$((19 + n))"

  # Idempotent: only add a node that isn't registered yet — re-runs (e.g. a head re-converge)
  # must not abort with "nodename already exists". The node set steps below still reapply config.
  # (If a node's PXE MAC changed, `wwctl node delete` it first, or use playbooks/add-compute.yml.)
  if wwctl node list "$node" 2>/dev/null | tail -n +3 | grep -q .; then
    echo "  $node already registered — skipping add" >&2
  else
    run wwctl node add "$node" \
      --ipaddr "$ip" --hwaddr "$pxe_mac" --netdev "$nic" \
      --netmask "$NETMASK" --gateway "$GATEWAY"
  fi

  # Runtime NIC uses DHCP — the cluster DHCP server reserves the IP by MAC, so the node
  # still comes up on its assigned .5 address. The registered --ipaddr above is kept so the
  # host overlay keeps writing /etc/hosts. The dhcp tag drives the repo's NetworkManager
  # overlay (installed below) to render `ipv4 method=auto` instead of a static address.
  run wwctl node set "$node" --yes --netname default --nettagadd dhcp=true

  if [ "$node" = "kvm-node-9" ]; then
    # node-9 (Supermicro) has two SATA SSDs whose /dev/sdX names are NOT stable
    # across boots (they swap), so address them by stable WWN (/dev/disk/by-id):
    #   2TB Samsung 860 QVO   (wwn ...9970fcac) -> primary scratch /localscratch
    #                                              (matches slurm.conf TmpDisk=1800000)
    #   250GB Samsung 840 EVO (wwn ...a08b0744) -> swap 16G + /localscratch2
    # --diskwipe clears stale signatures (the 2TB held an old md RAID member).
    big=/dev/disk/by-id/wwn-0x5002538e9970fcac
    small=/dev/disk/by-id/wwn-0x50025388a08b0744
    run wwctl node set "$node" --yes \
      --diskname "$big" --diskwipe \
      --partname scratch --partcreate --partnumber 1 \
      --fsname scratch --fsformat ext4 --fspath /localscratch
    run wwctl node set "$node" --yes \
      --diskname "$small" --diskwipe \
      --partname swap --partsize 16384 --partcreate --partnumber 1 \
      --fsname swap --fsformat swap --fspath swap
    run wwctl node set "$node" --yes \
      --diskname "$small" \
      --partname scratch2 --partcreate --partnumber 2 \
      --fsname scratch2 --fsformat ext4 --fspath /localscratch2
  else
    run wwctl node set "$node" --yes \
      --diskname /dev/nvme0n1 --diskwipe \
      --partname swap --partsize 16384 --partcreate --partnumber 1 \
      --fsname swap --fsformat swap --fspath swap --fswipe
    run wwctl node set "$node" --yes \
      --diskname /dev/nvme0n1 \
      --partname scratch --partcreate --partnumber 2 \
      --fsname scratch --fsformat ext4 --fspath /localscratch --fswipe
  fi
done

# Install the repo's DHCP NetworkManager overlay into the site overlay dir. Site overlays
# (/srv/warewulf/overlays) shadow the stock /usr/share ones, so this carries the full
# NetworkManager overlay with ww4-managed.ww patched to honor the dhcp tag (method=auto).
SITE_OV="${SITE_OV:-/srv/warewulf/overlays}"
run mkdir -p "$SITE_OV"
run cp -aT provision/warewulf/overlays/NetworkManager "$SITE_OV/NetworkManager"

run wwctl overlay build
echo "done. verify with: wwctl node list -a" >&2
