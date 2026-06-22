#!/usr/bin/env bash
#
# test-network-config.sh — offline render tests for the cluster DHCP addressing
# change. Renders the head nmstate template with sample vars (jinja2) and
# asserts: head cluster NIC (ens1f1) = DHCP with auto-* off (campus owns the
# default route + DNS), head campus NIC (ens1f0) stays static public.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

# Render a jinja2 template ($1) to stdout with the sample-var dict baked below.
render(){ python3 - "$1" <<'PY'
import sys, jinja2
v = dict(
    ansible_managed="ansible-managed",
    head_cluster_nic="ens1f1", head_campus_nic="ens1f0",
    head_ip="192.168.5.31", cluster_prefix=24,
    head_public_ip="128.120.143.172", head_public_prefix=24,
    head_public_gateway="128.120.143.1",
    head_public_dns=["128.120.136.129", "128.120.136.133", "128.120.136.134"],
    head_public_search="server.fiehnlab.ucdavis.edu",
    head_disabled_nics=["eno1", "eno2"],
    storage_nic="eno4", cluster_gateway="192.168.5.1",
    inventory_hostname="kvm-node-10",
    ansible_host="192.168.5.29", bios_boot=True,
    root_ssh_pubkeys=["ssh-ed25519 AAAA test"],
    storage_10g_mac="0c:c4:7a:78:a4:b7",
)
src = open(sys.argv[1]).read()
env = jinja2.Environment(undefined=jinja2.StrictUndefined)
print(env.from_string(src).render(**v))
PY
}

# Extract a single nmstate interface stanza ($2) from a rendered file ($1) to stdout.
# Stanzas look like:  "  - name: <iface>" ... up to the next "  - name:" line.
stanza(){ awk -v want="$2" '
  $0 ~ "- name: " want "$" {grab=1; print; next}
  grab && /^  - name:/ {grab=0}
  grab {print}
' "$1"; }

render "$ROOT/ansible/roles/head/templates/head-nmstate.yml.j2" > "$TMP/head.yml"
stanza "$TMP/head.yml" ens1f1 > "$TMP/head-cluster.yml"   # cluster NIC
stanza "$TMP/head.yml" ens1f0 > "$TMP/head-campus.yml"    # campus/public NIC

# Cluster NIC (ens1f1): DHCP on, and NONE of the .1 lease's gw/dns/routes accepted.
check "head cluster NIC is DHCP"               'dhcp: true'        "$TMP/head-cluster.yml"
check "head cluster NIC rejects lease DNS"     'auto-dns: false'   "$TMP/head-cluster.yml"
check "head cluster NIC rejects lease gateway" 'auto-gateway: false' "$TMP/head-cluster.yml"
check "head cluster NIC rejects lease routes"  'auto-routes: false'  "$TMP/head-cluster.yml"
check_not "no static .31 on the cluster NIC"   'ip: 192\.168\.5\.31' "$TMP/head-cluster.yml"
# Campus NIC (ens1f0): unchanged static public IP, and it must NOT be DHCP.
check "head campus NIC stays static (dhcp false)" 'dhcp: false'      "$TMP/head-campus.yml"
check "head campus NIC keeps its static public IP" 'ip: 128\.120\.143\.172' "$TMP/head-campus.yml"
check_not "campus NIC is not DHCP"             'dhcp: true'        "$TMP/head-campus.yml"
# Campus still owns the default route + DNS (file-wide is fine for the route block).
check "default route via campus" 'next-hop-interface: ens1f0' "$TMP/head.yml"

# ---- storage nmstate: single .5 NIC via DHCP, ACCEPTS the .1 gw + DNS ----
render "$ROOT/ansible/roles/storage/templates/storage-nmstate.yml.j2" > "$TMP/stor.yml"
stanza "$TMP/stor.yml" eno4 > "$TMP/stor-nic.yml"
check "storage NIC name rendered"     'name: eno4'        "$TMP/stor.yml"
check "storage NIC is DHCP"           'dhcp: true'        "$TMP/stor-nic.yml"
check "storage accepts lease DNS"     'auto-dns: true'    "$TMP/stor-nic.yml"
check "storage accepts lease gateway" 'auto-gateway: true' "$TMP/stor-nic.yml"
check "storage accepts lease routes"  'auto-routes: true'  "$TMP/stor-nic.yml"

# ---- storage kickstart: install-time DHCP, no static IP ----
render "$ROOT/provision/kickstart/storage-node.ks.j2" > "$TMP/stor.ks"
check "storage kickstart uses DHCP" 'network --device=.*--bootproto=dhcp' "$TMP/stor.ks"
check_not "storage kickstart has no static --ip" 'bootproto=dhcp.*--ip=' "$TMP/stor.ks"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
