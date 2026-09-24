# MikroTik SNMP monitoring

Adds the lab's MikroTik routers to Prometheus/Grafana via `snmp_exporter` (IF-MIB:
interface throughput, errors, oper status, uptime).

## What this adds
- `tasks/snmp_exporter.yml` — installs the upstream `snmp_exporter` static binary + a
  systemd unit on the monitoring host, uses the release's bundled snmp.yml (generator-produced) with our community swapped in.
- `prometheus.yml.j2` — a `mikrotik` scrape job (module `if_mib`, auth `public_v2`) over the targets in
  `mikrotik_snmp_targets` (group_vars).
- `files/dashboards/Infrastructure/mikrotik.json` — a Grafana dashboard.

## Before you deploy — set the vault secret
SNMP is already enabled **read-only, source-restricted** on the devices (community set on
each box; see the `networking` repo). Put that community string into the vault:

```
ansible-vault edit group_vars/all/vault.yml    # (or wherever vault_* live)
# add:  vault_snmp_community: "<the community string>"
```
Retrieve the string from any device if needed: `/snmp community print` on MAIN_ROUTER —
the `name` field IS the v2c community.

Then converge the monitoring role on the head:
```
ansible-playbook -i inventory/hosts.ini <site>.yml --tags monitoring --limit head
```
(`promtool check config` validates the scrape file automatically.)

## Coverage / caveats
- **Included** (reachable from the monitoring host): `MAIN_ROUTER` (scraped at its
  server-VLAN IP 192.168.5.1) and `SAC-1308` (10.10.22.2, via the GRE tunnel — confirm the
  head can reach it after first deploy).
- **fry-router (fiehnlab-gw, 192.168.137.1)** is intentionally **excluded**: it sits on the
  isolated fry-admin network and is not reachable from the monitoring host. To monitor it,
  run an snmp_exporter on `fry` (fry-ansible) and add a scrape via fry's HTTPS reverse proxy
  (the same pattern the `infra-nat`/`gpu` jobs use). SNMP is already enabled on it.
- **SwOS switches (9×)** are **not included**: their admin password is lost, so SNMP cannot
  be enabled on them yet. Once recovered, enable SNMP (same community) and add each to
  `mikrotik_snmp_targets` — the `if_mib` module already works for SwOS.

## Adding a device later
Enable SNMP on it (community `fiehnmon`-style, restricted to 192.168.5.31), then append to
`mikrotik_snmp_targets` in `group_vars/all/main.yml` and re-converge. No other change needed.

## Device registry & topology (inventory collector)
`tasks/mikrotik_inventory.yml` deploys `mikrotik-inventory.py` + a systemd timer (every 5
min) that logs into the routers as the **read-only `monitor` user**, pulls DHCP leases / ARP
/ neighbors, and writes node_exporter textfile metrics (`mikrotik_dhcp_lease`,
`mikrotik_neighbor`, `mikrotik_dhcp_leases_total`). The `Infrastructure/mikrotik-inventory.json`
dashboard turns these into a live device registry (who is registered on which VLAN), a
neighbor/topology table, AND a **"seen in the last 30 days"** table: every device seen within a rolling 30-day
window (including departed ones) with its **last-seen** time, newest first. Anything not
seen for 30 days drops off automatically. The 30d window is aligned with
`prometheus_retention` (30d) — if you change retention, adjust the panel window to match.

Vault: set `vault_mikrotik_monitor_password` to the read-only `monitor` user's password
(created on each router; a random secret). fry-router inventory is collected on fry
(fry-ansible), not here.
