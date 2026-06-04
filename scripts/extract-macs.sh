#!/usr/bin/env bash
#
# extract-macs.sh — distill inventory/nodes.csv into a Warewulf-ready
# node → provisioning-NIC → MAC map. Pure parsing, no SSH: works offline
# from the committed inventory.
#
# Provisioning-NIC heuristic, per node:
#   1. the physical NIC holding an IP on the provisioning subnet (PROV_SUBNET)
#   2. else (IP on a bond/bridge) the first UP physical NIC — flagged as a
#      guess to confirm against the BIOS PXE port
# PXE MAC = permanent (burned-in, ethtool -P) when it differs from the
# runtime MAC — bridge/bond-enslaved NICs share a runtime MAC, but the BIOS
# PXE ROM presents the burned-in one.
#
# Produces:
#   inventory/macs.csv   one row per physical NIC (machine-readable)
#   inventory/macs.md    proposed PXE map + full NIC table + warnings
#
# Usage:
#   ./scripts/extract-macs.sh
# Override via env:
#   CSV=inventory/nodes.csv  OUTDIR=inventory  PROV_SUBNET=192.168.5. \
#   ./scripts/extract-macs.sh
set -uo pipefail

CSV="${CSV:-inventory/nodes.csv}"
OUTDIR="${OUTDIR:-inventory}"
PROV_SUBNET="${PROV_SUBNET:-192.168.5.}"
case "$PROV_SUBNET" in *.) ;; *) PROV_SUBNET="${PROV_SUBNET}." ;; esac  # require trailing dot so 192.168.5 can't match 192.168.50.x

mkdir -p "$OUTDIR"

python3 - "$CSV" "$OUTDIR/macs.csv" "$OUTDIR/macs.md" "$PROV_SUBNET" <<'EOF'
import csv, re, sys

csv_in, out_csv, out_md, subnet = sys.argv[1:5]

# dev=mac[/perm=mac](state,speed,ips)  — as written by collect-inventory.sh
NIC_RE = re.compile(
    r'(?P<dev>[^=\s]+)=(?P<mac>[0-9a-f:]{17})'
    r'(?:/perm=(?P<perm>[0-9a-f:]{17}))?'
    r'\((?P<state>[^,]*),(?P<speed>[^,]*),(?P<ips>[^)]*)\)')

def parse_nics(field):
    nics = []
    for m in NIC_RE.finditer(field):
        n = m.groupdict()
        n['pxe_mac'] = n['perm'] or n['mac']
        n['ip4'] = '' if n['ips'] in ('', 'none') else n['ips']
        nics.append(n)
    return nics

def speed_mb(s):
    m = re.match(r'^(-?\d+)Mb$', s or '')
    return int(m.group(1)) if m else None

nodes = []
with open(csv_in) as f:
    for row in csv.DictReader(f):
        node = {'node': row['node'], 'reachable': row['reachable'] == 'yes',
                'default_nic': row.get('default_nic', ''), 'nics': [],
                'proposed': None, 'notes': []}
        if node['reachable']:
            node['nics'] = parse_nics(row['nics'])
            if 'NO_ETHTOOL' in row['nics']:
                node['notes'].append(
                    'WARNING: no ethtool on node — runtime MACs only, which '
                    'may be bond/bridge-shared and wrong for PXE')
            on_subnet = [n for n in node['nics']
                         if any(ip.startswith(subnet) for ip in n['ip4'].split(','))]
            if on_subnet:
                node['proposed'] = on_subnet[0]
            else:
                up = [n for n in node['nics'] if n['state'] == 'up']
                if up:
                    node['proposed'] = up[0]
                    node['notes'].append(
                        f"no physical NIC holds {subnet}x (IP on "
                        f"{node['default_nic'] or 'unknown'}) — PXE NIC is a "
                        f"guess, confirm against BIOS PXE port")
            sel = node['proposed']
            if sel:
                mb = speed_mb(sel['speed'])
                if mb is not None and 0 < mb < 1000:
                    node['notes'].append(
                        f"WARNING: {sel['speed']} link on {sel['dev']} — "
                        f"check cable/switch port")
        else:
            node['notes'].append('unreachable — collect when node returns')
        nodes.append(node)

# --- macs.csv: one row per physical NIC --------------------------------------
with open(out_csv, 'w', newline='') as f:
    w = csv.writer(f, quoting=csv.QUOTE_ALL, lineterminator='\n')
    w.writerow(['node', 'nic', 'pxe_mac', 'runtime_mac', 'state', 'speed',
                'ipv4', 'proposed_provisioning', 'notes'])
    for node in nodes:
        if not node['nics']:
            w.writerow([node['node'], '', '', '', '', '', '', 'no',
                        '; '.join(node['notes'])])
            continue
        for n in node['nics']:
            prop = n is node['proposed']
            w.writerow([node['node'], n['dev'], n['pxe_mac'], n['mac'],
                        n['state'], n['speed'], n['ip4'],
                        'yes' if prop else 'no',
                        '; '.join(node['notes']) if prop else ''])

# --- macs.md: proposed PXE map + full NIC table ------------------------------
with open(out_md, 'w') as f:
    f.write('# Provisioning-NIC MAC Map (Warewulf PXE)\n\n')
    f.write(f'_Derived from `{csv_in}` by extract-macs.sh '
            f'(provisioning subnet: `{subnet}x`)_\n\n')
    f.write('PXE MAC is the **permanent (burned-in)** address where it '
            'differs from the runtime MAC — the BIOS PXE ROM presents the '
            'burned-in one, not the bond/bridge runtime MAC.\n\n')
    f.write('## Proposed Warewulf mapping\n\n')
    f.write('| Node | Prov NIC | PXE MAC | Speed | IPv4 (today) | Notes |\n')
    f.write('|------|----------|---------|-------|--------------|-------|\n')
    for node in nodes:
        sel = node['proposed']
        notes = '; '.join(node['notes'])
        if sel:
            f.write(f"| {node['node']} | {sel['dev']} | `{sel['pxe_mac']}` "
                    f"| {sel['speed']} | {sel['ip4'] or '—'} | {notes} |\n")
        else:
            f.write(f"| {node['node']} | — | — | — | — | {notes} |\n")
    f.write('\n## All physical NICs\n\n')
    f.write('| Node | NIC | PXE MAC (perm) | Runtime MAC | State | Speed '
            '| IPv4 |\n')
    f.write('|------|-----|----------------|-------------|-------|-------'
            '|------|\n')
    for node in nodes:
        for n in node['nics']:
            mark = ' ←' if n is node['proposed'] else ''
            f.write(f"| {node['node']}{mark} | {n['dev']} | `{n['pxe_mac']}` "
                    f"| `{n['mac']}` | {n['state']} | {n['speed']} "
                    f"| {n['ip4'] or '—'} |\n")

print(f'Wrote:\n  {out_csv}\n  {out_md}')
EOF
