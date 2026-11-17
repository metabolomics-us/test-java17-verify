# MikroTik DHCP and neighbor inventory

The `mikrotik` and `mikrotik-fry` SNMP jobs measure router interfaces. They do not
provide the DHCP registrations and discovered neighbors shown by the Device
Registry dashboard. Those require the separate, read-only SSH collector.

## Recovery — 2026-10-22

Both SNMP jobs have a healthy target in live Prometheus. Whiteale had lost the
inventory script, service, timer, credentials file and Paramiko package. The collector
was previously deployed in September (PR #187), but was absent from provisioning.
Neither the current local vault, historical September vaults, nor Whiteale's own
vault contains `vault_mikrotik_monitor_password`. The documented temporary
`.monpw` file is absent. Existing workstation SSH keys could not reach either
documented MAIN router address; no router accounts or configuration were changed.

The operator supplied an authorized SSH account. MAIN was authenticated through
Whiteale against its pre-existing workstation SSH host key and its identity was
verified as `MAIN_ROUTER`. The collector is now restored on Whiteale, using that
account solely for fixed read-only inventory commands. The service is locally
unprivileged; credentials are in `/etc/mikrotik-inventory.env`, owned by root with
mode 0600. No router account, password, firmware, or firewall was changed.

Initial verified inventory: **77 DHCP registrations and 6 neighbor adjacencies**.
SAC remains excluded from collection because no independently trusted SAC SSH key
was recovered. Its absence is unknown coverage, not zero devices. SNMP success is
not evidence that these inventories were collected.

The first service attempt exposed a Paramiko compatibility issue: an existing RSA
host-key pin caused selection of the SHA-1 `ssh-rsa` signature, rejected by RHEL 9.
Disabling only that legacy signature negotiates the router's supported RSA SHA-2
signature against the same pinned public key. No system crypto policy or host-key
verification was weakened.

## Reconfigure or add SAC coverage

Use the protected secret store to populate `vault_mikrotik_monitor_password` in the
Ansible vault; never place it in chat, a shell command, Git plaintext, or a report.
`mikrotik_inventory_user` defaults to `monitor`; the authorized recovery uses
`wohlgemuth`. Prefer a dedicated read-only account when its credential becomes
available. A reset or new router account is a separate operator action.

Set `mikrotik_inventory_known_hosts` to verified OpenSSH host keys for
`192.168.5.1` and `10.10.22.2`, obtained from an existing trusted record or an
independently authenticated router console. The collector rejects unknown or
changed keys. A fresh network keyscan alone does not establish trust.

Enabling the collector takes all three, in this order, because a partial enable must not
install a collector that cannot authenticate or cannot verify the router it talks to:

1. `vault_mikrotik_monitor_password` — the credential, in the vault.
2. `mikrotik_inventory_known_hosts` — verified host keys, as above.
3. `mikrotik_inventory_enabled: true` — the switch, in host/group vars, never on the
   command line.

`mikrotik_inventory_enabled` defaults to `false`. It is a variable rather than "does the
credential exist" because `vault_mikrotik_monitor_password` is a committed encrypted value
that may be present but unusable: keying the gate on its existence made the host-key assert
run on every `--tags monitoring` convergence and abort the play — certificate probe,
Grafana and Prometheus included — while no pinned keys existed (2026-11-16). The role still
never removes an existing installation.

`tasks/mikrotik_inventory.yml` with all three set restores the original Paramiko dependency, an
unprivileged collector, a root-only environment file and a five-minute timer.
`mikrotik_inventory_main_host` defaults to `192.168.5.1`;
`mikrotik_inventory_sac_host` defaults to `10.10.22.2` and can explicitly be empty
to configure only MAIN, as in the recovered deployment. SAC connections use the existing SSH tunnel through MAIN.
The router identities must match `MAIN_ROUTER` and `SAC-1308`.

After a scoped monitoring deployment on Whiteale, verify:

```sh
systemctl status mikrotik-inventory.timer mikrotik-inventory.service
promtool check metrics < /var/lib/node_exporter/textfile_collector/mikrotik_inventory.prom
```

In Prometheus, check `mikrotik_up`,
`time() - mikrotik_inventory_collection_timestamp_seconds`,
`mikrotik_dhcp_leases` and `mikrotik_neighbor_entries`. Success needs recent
collection (normally under six minutes), `mikrotik_up=1`, and plausible values.
Existing node_exporter textfile scraping supplies these metrics; no new listener,
firewall rule, router change, or Prometheus scrape job is necessary.

Each completed attempt atomically replaces the snapshot. Failed routers emit
`mikrotik_up=0` and no inventory samples; healthy zero registrations have an explicit
count of zero. A stopped or timed-out collector leaves an aging timestamp, which
must not be interpreted as fresh success. Registered leases and discovered
adjacencies are not proof of device reachability or deduplicated physical devices.

## Local validation

```sh
python3 -m unittest discover -s ansible/roles/monitoring/files -p test_mikrotik_inventory.py
python3 -m py_compile ansible/roles/monitoring/files/mikrotik-inventory.py
```

Tests cover partial failures, identity mismatch, timeout and RouterOS errors,
metric escaping/deduplication, explicit healthy zero counts, atomic publication,
the configured account, and pinned RSA SHA-2 negotiation. MAIN authentication,
inventory parsing, service completion, and the five-minute timer were verified live.
SAC authentication and collection remain unverified.
