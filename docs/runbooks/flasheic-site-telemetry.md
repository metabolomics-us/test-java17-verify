# FlashEIC website, telemetry collector and node id

Automates sections 2 to 6 of `docs/specs/flasheic-website-telemetry-2026-11-14/RUNBOOK.md` in
`metabolomics-us/flasheic`. Roles: `nginx` (vhost + includes), `flasheic_nodes` (node unit, hostname
check), `flasheic_telemetry` (collector, token, directories), `flasheic_deploy` (CI deploy hook).

## What each role does

- `nginx`: ships `flasheic.conf`, `flasheic-site.inc`, `flasheic-site-headers.inc` and
  `flasheic-ratelimit.conf` (byte-identical copies of `deploy/whiteale/nginx/` in the flasheic repo).
  `/internal` is gated to the admin allowlist.
- `flasheic_nodes`: unit now sets `--env FLASHEIC_NODE_ID=%H`. Asserts each node's hostname equals its
  inventory name (`ssh <node> hostname`), updates the Warewulf overlay, and pushes the unit to the running
  nodes with `daemon-reload` (no restart; the next deploy roll restarts them, so no reboot is needed).
- `flasheic_telemetry`: user `flasheic-telemetry`, `/srv/flasheic-site`, `/srv/flasheic-telemetry/public`,
  `/etc/flasheic/telemetry-token` (generated once on the head, root 0600, never in git or the vault), the same
  token as `FLASHEIC_TELEMETRY_TOKEN` in `/mnt/beegfs/opt/flasheic/etc/flasheic.env`, and the collector
  service + 1-minute timer (runs `python -m flasheic.telemetry.collector` inside `current.sif`).
- `flasheic_deploy`: CI public key replaced (the old private key was lost); a deploy now also runs
  `deploy.sh --site` after `--verify` (also on the "already current" path). A site failure fails the run but
  does not roll the backend back.

## Ordering

The token must be set on the nodes only after nginx has the `/internal` gate. `site.yml` runs `nginx`
before `flasheic_telemetry`; keep it that way. The nodes read the token at their next restart (deploy roll).

## Apply (on the head, from `/root/cluster`)

```bash
ansible-playbook site.yml --tags nginx,flasheic_nodes,flasheic_telemetry,flasheic_deploy --check --diff
ansible-playbook site.yml --tags nginx,flasheic_nodes,flasheic_telemetry,flasheic_deploy
sudo nginx -t   # the nginx role does not run it for you
```

Then follow RUNBOOK.md section 7 (smoke tests). The Woodpecker secret `flasheic_deploy_ssh_key` must hold
the private half of the new key.

## Rollback

Disable the collector: `systemctl disable --now flasheic-telemetry-collector.timer`. Remove
`FLASHEIC_TELEMETRY_TOKEN` from the node env file and restart to switch the endpoint off (404).
