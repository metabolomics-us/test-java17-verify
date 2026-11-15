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
- `flasheic_telemetry`: user `flasheic-telemetry`, `/srv/flasheic-telemetry/public` (`/srv/flasheic-site` is owned by `flasheic_deploy`),
  `/etc/flasheic/telemetry-token` (generated once on the head, root 0600, never in git or the vault), the same
  token as `FLASHEIC_TELEMETRY_TOKEN` in `/mnt/beegfs/opt/flasheic/etc/flasheic.env`, and the collector
  service + 1-minute timer (runs `python -m flasheic.telemetry.collector` inside `current.sif`).
- `flasheic_deploy`: CI public key replaced (the old private key was lost); a deploy now also runs
  `deploy.sh --site` after `--verify` (also on the "already current" path). A site failure fails the run but
  does not roll the backend back.

## Go-live order

1. `ansible-playbook site.yml --tags flasheic_deploy` (new CI key, the deploy runner that knows `--site`, and `/srv/flasheic-site`). Put the private half of the new key in the Woodpecker secret `flasheic_deploy_ssh_key`.
2. Merge flasheic#165 right after step 1. Between the two, the new runner calls `deploy.sh --site` only if the checked-out commit's `deploy.sh` has it (it skips otherwise), so the window is harmless but the website is not released until #165 is deployed.
   Merge flasheic#165. CI deploys the backend image and the site.
3. `ansible-playbook site.yml --tags nginx,flasheic_nodes,flasheic_telemetry --check --diff`, then without `--check --diff`, from `/root/cluster`. This installs the vhost and `/internal` gate, the node unit (pushed to the running nodes, `daemon-reload` only), the token, and then a locked rolling restart of the nodes (`flock /run/flasheic-deploy.lock deploy.sh --roll` from the deploy checkout) so they pick up `FLASHEIC_NODE_ID` and the token. Only after that does it run the collector once, assert it succeeded, and enable the timer.
4. Verify with RUNBOOK.md section 7.

## Safety ordering

The token is written only if the live nginx (`nginx -T`) carries the `/internal` gate; the role then reloads nginx before writing it. The nginx role also flushes its reload before later roles. `--tags flasheic_telemetry` alone is therefore safe. A node that is down is skipped with a warning (the overlay covers its next boot), and the rolling restart and the collector trial run are skipped too: once the node is back, run `flock /run/flasheic-deploy.lock /var/lib/flasheic-deploy/repo/deploy/whiteale/deploy.sh --roll` and re-apply `--tags flasheic_telemetry`. nginx is reloaded only when the loaded configuration changed. The one-shot collector run happens only when something changed; a status 1 with no fetch/clock/node-id/apptainer errors (no rollup minutes yet) is accepted. In `--check`, the gate assertion is skipped, and each reachable node's hostname must equal its inventory name.

## Rollback and kill switch

Set `flasheic_telemetry_enabled: false` and apply `--tags flasheic_telemetry`: the token line is removed from the node env file, the nodes are rolled (the endpoint answers 404), and the collector timer is disabled. The nginx role runs `nginx -t` before reloading. Remove `/srv/flasheic-telemetry/public/*.json` if the site should answer 503 `{"available":false}`.

## Tests

`scripts/test-flasheic-deploy-run.sh` renders the deploy runner and runs it against a recording `deploy.sh` (needs `flock`, so it runs on Linux). `scripts/test-flasheic-parity.sh` pins the copied flasheic files by sha256; refresh it with the files.
