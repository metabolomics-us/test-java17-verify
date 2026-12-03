#!/usr/bin/env python3
"""Woodpecker agent watchdog, run as a container next to the agent.

Every interval it does three things and logs one line:
  a) restarts a wedged agent: its recent log shows `task not found` or
     `failed to extend workflow lease`, or the container is missing. The restart is
     `docker kill woodpecker-agent`; the unit's `--rm` + Restart=on-failure recreates it.
     A cooldown between kills stops a flapping agent being killed forever.
  b) reaps compose projects named like agar-e2e-<n> whose oldest container is older
     than the limit (a hung e2e stack otherwise lives for days).
  c) posts a short status message to agar, only if AGAR_ALERT_TOKEN and AGAR_ALERT_ROOM
     are both set. The token is read from the environment and never logged.

Stdlib only; talks to the host daemon through the docker CLI on the mounted socket.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Mapping, Sequence

WEDGE_MARKERS: tuple[str, ...] = ("task not found", "failed to extend workflow lease")
DEFAULT_MARKER_THRESHOLD = 5
DEFAULT_PROJECT_RE = re.compile(r"^agar-e2e-")
DEFAULT_ALERT_URL = "https://agar.metabolomics.us"


# ── decisions: pure functions ──────────────────────────────────────────────────

def wedge_reason(log_text: str, agent_present: bool, threshold: int = DEFAULT_MARKER_THRESHOLD) -> str | None:
    """Why the agent should be restarted, or None when it looks fine.

    A single marker line is normal when a pipeline is cancelled while others run, and
    killing the agent loses every in-flight workflow. A wedged agent repeats the error on
    every lease extension, so it takes `threshold` marker lines in the window.
    """
    if not agent_present:
        return "agent container missing"
    for marker in WEDGE_MARKERS:
        if log_text.count(marker) >= threshold:
            return f"log: {marker}"
    return None


def cooldown_elapsed(now: datetime, last_kill: datetime | None, cooldown: timedelta) -> bool:
    return last_kill is None or now - last_kill >= cooldown


def parse_docker_time(text: str) -> datetime:
    """Docker prints RFC3339 with nanoseconds; datetime keeps microseconds."""
    trimmed = re.sub(r"(\.\d{6})\d+", r"\1", text)
    return datetime.fromisoformat(trimmed.replace("Z", "+00:00"))


def stale_projects(
    created: Mapping[str, Sequence[datetime]],
    now: datetime,
    max_age: timedelta,
    pattern: re.Pattern[str],
) -> list[str]:
    """Matching projects whose OLDEST container is older than max_age."""
    return sorted(
        name
        for name, times in created.items()
        if times and pattern.search(name) and now - min(times) > max_age
    )


@dataclass(frozen=True)
class State:
    kill_count: int = 0
    last_kill: datetime | None = None

    @staticmethod
    def from_json(text: str) -> "State":
        try:
            raw = json.loads(text)
            last = raw.get("last_kill")
            return State(int(raw.get("kill_count", 0)), datetime.fromisoformat(last) if last else None)
        except (ValueError, TypeError, AttributeError):
            return State()

    def to_json(self) -> str:
        return json.dumps(
            {"kill_count": self.kill_count, "last_kill": self.last_kill.isoformat() if self.last_kill else None}
        )

    def record_kill(self, now: datetime) -> "State":
        return State(self.kill_count + 1, now)


def parse_env_file(text: str) -> dict[str, str]:
    """KEY=VALUE lines; blank lines and # comments ignored; matching quotes stripped."""
    out: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        out[key.strip()] = value
    return out


@dataclass(frozen=True)
class AlertConfig:
    url: str
    room: str
    token: str = field(repr=False)


def alert_config(env: Mapping[str, str]) -> AlertConfig | None:
    token = env.get("AGAR_ALERT_TOKEN", "").strip()
    room = env.get("AGAR_ALERT_ROOM", "").strip()
    if not token or not room:
        return None
    base = env.get("AGAR_ALERT_URL", DEFAULT_ALERT_URL).rstrip("/")
    return AlertConfig(f"{base}/api/v1/room/messages", room, token)


def alert_payload(cfg: AlertConfig, text: str, idempotency_key: str) -> str:
    return json.dumps({"room": cfg.room, "type": "status", "body": text, "idempotency_key": idempotency_key})


# ── effects: docker and agar ───────────────────────────────────────────────────

def docker(*args: str, check: bool = False) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["docker", *args], capture_output=True, text=True, check=check, timeout=300)


def agent_present(name: str) -> bool:
    return docker("inspect", "--type", "container", name).returncode == 0


def running_step_containers(name_filter: str) -> list[str]:
    return docker("ps", "-q", "--filter", f"name={name_filter}").stdout.split()


def recent_agent_log(name: str, window: str) -> str:
    proc = docker("logs", "--since", window, name)
    return proc.stdout + proc.stderr


def project_creation_times() -> dict[str, list[datetime]]:
    ids = docker("ps", "-aq", "--filter", "label=com.docker.compose.project").stdout.split()
    if not ids:
        return {}
    out: dict[str, list[datetime]] = {}
    for item in json.loads(docker("inspect", *ids).stdout):
        project = item["Config"]["Labels"].get("com.docker.compose.project")
        if project:
            out.setdefault(project, []).append(parse_docker_time(item["Created"]))
    return out


def reap(project: str) -> str:
    down = docker("compose", "-p", project, "down", "-v", "--remove-orphans")
    left = docker("ps", "-aq", "--filter", f"label=com.docker.compose.project={project}", "--filter", "status=created").stdout.split()
    if left:
        docker("rm", "-f", *left)
    return f"{project}(down rc={down.returncode}, created-removed={len(left)})"


def post_alert(cfg: AlertConfig, text: str) -> str:
    req = urllib.request.Request(
        cfg.url,
        data=alert_payload(cfg, text, f"wpci-watchdog-{uuid.uuid4()}").encode(),
        headers={"Authorization": f"Bearer {cfg.token}", "Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return f"alert=posted({resp.status})"
    except urllib.error.HTTPError as exc:
        return f"alert=failed(http {exc.code})"
    except (urllib.error.URLError, OSError) as exc:
        return f"alert=failed({type(exc).__name__})"


def read_alert_env(env: Mapping[str, str]) -> dict[str, str]:
    """Process env, overlaid by the alert file, which is re-read every run."""
    path = Path(env.get("WATCHDOG_ALERT_ENV_FILE", "/config/alert.env"))
    try:
        return {**env, **parse_env_file(path.read_text())}
    except OSError:
        return dict(env)


def load_state(path: Path) -> State:
    try:
        return State.from_json(path.read_text())
    except OSError:
        return State()


def save_state(path: Path, state: State) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(state.to_json())
    tmp.replace(path)


# ── one run ────────────────────────────────────────────────────────────────────

def run_once(env: Mapping[str, str], now: datetime) -> str:
    agent = env.get("WATCHDOG_AGENT_NAME", "woodpecker-agent")
    window = env.get("WATCHDOG_LOG_WINDOW", "5m")
    cooldown = timedelta(minutes=int(env.get("WATCHDOG_COOLDOWN_MINUTES", "15")))
    max_age = timedelta(hours=float(env.get("WATCHDOG_E2E_MAX_AGE_HOURS", "3")))
    pattern = re.compile(env.get("WATCHDOG_E2E_PROJECT_RE", DEFAULT_PROJECT_RE.pattern))
    state_path = Path(env.get("WATCHDOG_STATE_DIR", "/state")) / "state.json"
    dry = env.get("WATCHDOG_DRY_RUN") == "1"
    actions: list[str] = []

    state = load_state(state_path)
    present = agent_present(agent)
    threshold = int(env.get("WATCHDOG_MARKER_THRESHOLD", str(DEFAULT_MARKER_THRESHOLD)))
    reason = wedge_reason(recent_agent_log(agent, window) if present else "", present, threshold)
    if reason is None:
        agent_note = "agent=ok"
    elif not cooldown_elapsed(now, state.last_kill, cooldown):
        agent_note = f"agent=wedged({reason}) kill=skipped(cooldown)"
    elif present and (steps := running_step_containers(env.get("WATCHDOG_STEP_NAME_FILTER", "^wp_"))):
        # Killing the agent kills its steps; a wedged agent keeps no healthy work, so wait.
        agent_note = f"agent=wedged({reason}) kill=deferred({len(steps)} steps running)"
    else:
        rc = 0 if dry else docker("kill", agent).returncode
        agent_note = f"agent=wedged({reason}) kill=rc{rc}{'(dry)' if dry else ''}"
        if rc == 0:  # a failed kill (nothing to kill) is logged, not alerted every run
            state = state.record_kill(now)
            save_state(state_path, state)
            actions.append(f"woodpecker agent restart ({reason}); kills so far: {state.kill_count}")

    stale = stale_projects(project_creation_times(), now, max_age, pattern)
    reaped = [p if dry else reap(p) for p in stale]
    if reaped:
        actions.append(f"reaped stale e2e stacks: {', '.join(reaped)}")

    alert_note = "alert=none"
    cfg = alert_config(read_alert_env(env))
    if actions and cfg is not None:
        alert_note = post_alert(cfg, "CI watchdog on kvm-node-12: " + "; ".join(actions))
    elif actions:
        alert_note = "alert=disabled"
    return f"{agent_note} kills_total={state.kill_count} reaped={len(reaped)}{' ' + ','.join(reaped) if reaped else ''} {alert_note}"


def main(argv: Sequence[str]) -> int:
    env = os.environ
    interval = int(env.get("WATCHDOG_INTERVAL_SECONDS", "300"))
    loop = "--once" not in argv
    while True:
        now = datetime.now(timezone.utc)
        try:
            line = run_once(env, now)
        except Exception as exc:  # noqa: BLE001 - a failed run must be logged, never end the loop
            line = f"run=error({type(exc).__name__}: {exc})"
        print(f"{now.isoformat(timespec='seconds')} wpci-watchdog {line}", flush=True)
        if not loop:
            return 0
        time.sleep(interval)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
