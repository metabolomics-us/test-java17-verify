#!/usr/bin/env bash
# test-woodpecker-agent-watchdog.sh — the watchdog that un-wedges the CI agent.
#
# WHY. 2026-12-03: the agent logged only "queue: task not found" / "failed to extend
# workflow lease" for ~10 h, ran nothing, and docker still called it healthy; hung
# agar-e2e compose stacks piled up. The watchdog (roles/woodpecker/files/agent-watchdog)
# kills a wedged agent and reaps stale e2e stacks.
#
# 1. decision logic: pure functions over sample log text and timestamps (unittest).
# 2. smoke: the real image against throwaway containers and a throwaway compose project,
#    through the real docker daemon. No mocks. Needs docker; without it the smoke is
#    skipped unless WATCHDOG_REQUIRE_DOCKER=1.
# Picked up by scripts/test-all.sh by glob.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
D="$ROOT/ansible/roles/woodpecker/files/agent-watchdog"
fail=0
ok(){ echo "  ok: $1"; }
no(){ echo "  FAIL: $1"; fail=1; }

echo "--- decision logic"
if python3 -m unittest discover -s "$D" -p 'test_*.py' -q 2>&1 | tail -3 | tee /dev/stderr | grep -q '^OK'; then ok "unit tests"; else no "unit tests"; fi

echo "--- smoke against the real docker daemon"
if ! docker info >/dev/null 2>&1; then
  if [ "${WATCHDOG_REQUIRE_DOCKER:-0}" = "1" ]; then no "docker unavailable (WATCHDOG_REQUIRE_DOCKER=1)"
  else echo "  WARN: docker unavailable; smoke skipped"; fi
  exit "$fail"
fi

RUNARGS=$(herdr-eng cleanup --print-run-args 2>/dev/null || echo "--rm --label herdr.ephemeral=1")
# shellcheck disable=SC2206
RUN=($RUNARGS)
# shellcheck disable=SC2206
RUN_D=(${RUNARGS//--rm/})   # detached "agent" stand-ins must outlive the watchdog kill
TAG="wpwd-smoke-$$"
IMG="wpci-agent-watchdog:$TAG"
AGENT="wpwd-agent-$$"
PROJ="wpwd-e2e-$$"
STATE="wpwd-state-$$"
WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/wpwd.XXXXXX")
cleanup(){
  docker rm -f "$AGENT" "wpwd-step-$$-1" >/dev/null 2>&1
  docker compose -p "$PROJ" down -v --remove-orphans >/dev/null 2>&1
  docker ps -aq --filter "label=com.docker.compose.project=$PROJ" | xargs docker rm -f >/dev/null 2>&1
  docker volume rm "$STATE" >/dev/null 2>&1
  docker rmi "$IMG" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

if ! docker build -q -t "$IMG" "$D" >/dev/null; then no "image builds"; exit 1; fi
ok "image builds"
BASE=$(docker image inspect "$IMG" --format '{{.Id}}' >/dev/null && echo docker:29-cli)

watch(){ # extra -e flags as args; always --once, always our own agent/project names
  docker run "${RUN[@]}" --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges -v /var/run/docker.sock:/var/run/docker.sock -v "$STATE:/state" \
    -e WATCHDOG_AGENT_NAME="$AGENT" -e WATCHDOG_STEP_NAME_FILTER="^wpwd-step-$$" -e WATCHDOG_E2E_PROJECT_RE="^$PROJ\$" "$@" "$IMG" --once 2>&1
}

# a0: a single marker line (a cancelled pipeline) is not a wedge
docker run -d "${RUN_D[@]}" --name "$AGENT" "$BASE" sh -c 'echo "failed to extend workflow lease: task not found"; sleep 600' >/dev/null
sleep 2
out=$(watch -e WATCHDOG_E2E_MAX_AGE_HOURS=999); echo "    $out"
if grep -q "agent=ok" <<<"$out" && [ "$(docker inspect -f '{{.State.Running}}' "$AGENT")" = "true" ]; then ok "one marker line does not kill"; else no "killed on one line: $out"; fi
docker rm -f "$AGENT" >/dev/null

# a: wedged "agent" (a real running container whose log carries the marker)
docker run -d "${RUN_D[@]}" --name "$AGENT" "$BASE" sh -c 'for i in 1 2 3 4 5 6; do echo "grpc error: extend(): queue: task not found"; done; sleep 600' >/dev/null
sleep 2
out=$(watch -e WATCHDOG_E2E_MAX_AGE_HOURS=999); echo "    $out"
grep -q "kill=rc0" <<<"$out" && ok "wedged agent is killed" || no "wedged agent not killed: $out"
[ "$(docker inspect -f '{{.State.Running}}' "$AGENT" 2>/dev/null)" = "false" ] && ok "container really stopped" || no "container still running"

# b: cooldown holds the second kill, even though the container is now gone
out=$(watch -e WATCHDOG_E2E_MAX_AGE_HOURS=999); echo "    $out"
grep -q "kill=skipped(cooldown)" <<<"$out" && ok "cooldown blocks a second kill" || no "cooldown not honoured: $out"
grep -q "kills_total=1" <<<"$out" && ok "kill count kept in the state volume" || no "kill count lost: $out"

# c: a healthy agent is left alone
docker rm -f "$AGENT" >/dev/null; docker volume rm "$STATE" >/dev/null
docker run -d "${RUN_D[@]}" --name "$AGENT" "$BASE" sh -c 'echo "starting Woodpecker agent"; sleep 600' >/dev/null
sleep 2
out=$(watch -e WATCHDOG_E2E_MAX_AGE_HOURS=999); echo "    $out"
grep -q "agent=ok" <<<"$out" && [ "$(docker inspect -f '{{.State.Running}}' "$AGENT")" = "true" ] && ok "healthy agent untouched" || no "healthy agent mishandled: $out"

# c2: a wedged agent with step containers running is not killed (that would kill the steps)
docker rm -f "$AGENT" >/dev/null; docker volume rm "$STATE" >/dev/null
docker run -d "${RUN_D[@]}" --name "$AGENT" "$BASE" sh -c 'for i in 1 2 3 4 5 6; do echo "queue: task not found"; done; sleep 600' >/dev/null
docker run -d "${RUN_D[@]}" --name "wpwd-step-$$-1" "$BASE" sleep 600 >/dev/null
sleep 2
out=$(watch -e WATCHDOG_E2E_MAX_AGE_HOURS=999); echo "    $out"
if grep -q "kill=deferred(1 steps running)" <<<"$out" && [ "$(docker inspect -f '{{.State.Running}}' "$AGENT")" = "true" ]; then ok "kill deferred while steps run"; else no "kill not deferred: $out"; fi
docker rm -f "wpwd-step-$$-1" "$AGENT" >/dev/null

# d: stale e2e stack is torn down (running container, volume, leftover Created container)
cat >"$WORK/compose.yml" <<YML
services:
  web:
    image: $BASE
    command: ["sleep", "600"]
    volumes: ["data:/data"]
volumes:
  data: {}
YML
docker compose -p "$PROJ" -f "$WORK/compose.yml" up -d >/dev/null 2>&1 || no "compose project up"
docker create --name "$PROJ-stuck" --label "com.docker.compose.project=$PROJ" "$BASE" true >/dev/null
# not yet old enough: kept
out=$(watch -e WATCHDOG_E2E_MAX_AGE_HOURS=3); echo "    $out"
[ -n "$(docker ps -aq --filter "label=com.docker.compose.project=$PROJ")" ] && ok "young stack is kept" || no "young stack was reaped"
sleep 1
mkdir "$WORK/cfg"
printf 'AGAR_ALERT_TOKEN=smoke-token-not-real\nAGAR_ALERT_ROOM=smoke/room\nAGAR_ALERT_URL=http://127.0.0.1:9\n' >"$WORK/cfg/alert.env"
out=$(watch -v "$WORK/cfg:/config:ro" -e WATCHDOG_E2E_MAX_AGE_HOURS=0.0001); echo "    $out"
[ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$PROJ")" ] && ok "stale stack and its Created leftover are gone" || no "stack survived: $out"
[ -z "$(docker volume ls -q --filter "label=com.docker.compose.project=$PROJ")" ] && ok "stack volume removed (-v)" || no "stack volume survived"

# e: alert file is read each run; an unreachable agar is logged, and the token never is
grep -q "alert=failed" <<<"$out" && ok "alert attempted from the mounted file" || no "alert not attempted: $out"
grep -q "smoke-token-not-real" <<<"$out" && no "token leaked into the log" || ok "token not logged"

echo "--- $([ "$fail" -eq 0 ] && echo 'watchdog behaves' || echo 'SEE FAILURES ABOVE')"
exit "$fail"
