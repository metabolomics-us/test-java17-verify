# Woodpecker agent watchdog

A container (`woodpecker-agent-watchdog`, `--restart unless-stopped`) on the CI host
(kvm-node-12, ci.metabolomics.us). Deployed by the `woodpecker` role
(`tasks/watchdog.yml`, `woodpecker_agent_watchdog: true` in `group_vars/head.yml`).
Source: `ansible/roles/woodpecker/files/agent-watchdog/`.

## Why
2026-12-03: the local Docker agent logged only `queue: task not found` and
`failed to extend workflow lease` for about 10 hours, ran no steps, and docker still
reported it healthy. A restart fixed it. Hung `agar-e2e-<n>` / `agar-e2e-pi-<n>` compose
stacks also stayed up for hours to days.

## What it does (every 5 minutes, one log line per run)
1. **Wedged agent.** If `docker logs --since 5m woodpecker-agent` holds at least 5 lines
   with `task not found` (or 5 with `failed to extend workflow lease`), run
   `docker kill woodpecker-agent`. The unit's `--rm` and `Restart=on-failure` recreate it.
   One or two such lines are normal (a pipeline cancelled while others run), so a single
   occurrence does not kill; a wedged agent repeats the error on every lease extension.
   While `wp_*` step containers are running the kill is deferred (it would kill them);
   the line says `kill=deferred(N steps running)`. At most one kill per 15 minutes; the
   count and last kill time live in the `woodpecker-agent-watchdog-state` volume. A missing
   agent is logged (there is nothing to kill; systemd owns recreating it).
2. **Stale e2e stacks.** Compose projects matching `^agar-e2e-` whose oldest container is
   older than 3 hours get `docker compose -p <p> down -v --remove-orphans`, then any
   leftover `Created` containers of that project are removed.
3. **Alert (optional).** Only if `AGAR_ALERT_TOKEN` and `AGAR_ALERT_ROOM` are both set, it
   posts a `status` message to `POST https://agar.metabolomics.us/api/v1/room/messages`
   (room goes in the body). Otherwise it logs only.

## Enabling alerts (by hand; no token is ever in the repo)
Edit `/etc/woodpecker/agent-watchdog.d/alert.env` on the host (root, 0600), uncomment and
fill both variables. It is re-read every run: no restart. The role creates the file once
and never rewrites it.

## Operating
```
docker logs --tail 20 woodpecker-agent-watchdog      # one line per run
docker exec woodpecker-agent-watchdog python3 -I /app/agent_watchdog.py --once   # run now
```
Settings (interval, cooldown, age, project regex) are role variables
`woodpecker_agent_watchdog_*`, rendered to `/etc/woodpecker/agent-watchdog.env`. The image
tag is a hash of its build context, so a script change rebuilds and recreates the
container on the next converge.

## Tests
`scripts/test-woodpecker-agent-watchdog.sh`: unit tests for the decision logic (pure
functions), then a smoke run of the real image against throwaway containers and a throwaway
compose project (needs docker; `WATCHDOG_REQUIRE_DOCKER=1` makes a missing daemon a failure).

## Version note
The agent image digest `woodpecker_agent_image` is the official `v3.20.1` index digest
(`docker buildx imagetools inspect woodpeckerci/woodpecker-agent:v3.20.1`), and its
revision `3f1bb0bd…` is the `v3.20.1` tag commit. The agent still logs
`version: next-3f1bb0bd0d` at startup: that is how upstream builds the release binary, not
a dev build. Keep `woodpecker_agent_image` in step with `woodpecker_version`
(see woodpecker-upgrade.md).
