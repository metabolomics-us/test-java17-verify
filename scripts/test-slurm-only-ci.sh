#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
from pathlib import Path
import yaml
root = Path('ansible')
head = yaml.safe_load((root / 'group_vars/head.yml').read_text())
assert head['woodpecker_local_agent'] is False, 'head must not run a direct Docker CI agent'
assert not head.get('woodpecker_agent_watchdog', False), 'retired head agent must not have a watchdog'
tasks = yaml.safe_load((root / 'roles/woodpecker/tasks/main.yml').read_text())
retire = [t for t in tasks if t.get('ansible.builtin.include_tasks') == 'retire-local-agent.yml']
assert len(retire) == 1 and retire[0]['when'] == 'not woodpecker_local_agent', 'disabled flag must actively retire an existing agent'
retirement = yaml.safe_load((root / 'roles/woodpecker/tasks/retire-local-agent.yml').read_text())
stops = [t['ansible.builtin.systemd'] for t in retirement if 'ansible.builtin.systemd' in t and t['ansible.builtin.systemd'].get('name') == 'woodpecker-agent.service']
assert any(t.get('state') == 'stopped' and t.get('enabled') is False for t in stops), 'existing agent must stop and remain disabled'
guards = [t['ansible.builtin.copy'] for t in retirement if 'ansible.builtin.copy' in t]
assert any('ExecCondition=/usr/bin/false' in t.get('content', '') for t in guards), 'manual restart must not bypass Slurm-only policy'
assert any(t.get('ansible.builtin.command', {}).get('argv') == ['docker', '--host=unix:///var/run/docker.sock', 'rm', '-f', 'woodpecker-agent-watchdog'] for t in retirement), 'retire the obsolete watchdog too'
includes = [i for i,t in enumerate(retirement) if t.get('ansible.builtin.include_tasks') == 'require-idle-head-ci.yml']
stop_index = next(i for i,t in enumerate(retirement) if t.get('name') == 'Stop and disable the direct head agent')
assert len(includes) == 2 and includes[0] < stop_index < includes[1], 'check for build containers both before and after stopping admission'
reloads = [t for t in retirement if t.get('ansible.builtin.systemd', {}).get('daemon_reload')]
assert any('when' not in t for t in reloads), 'reload must repair an interrupted prior run'
admission = next(i for i,t in enumerate(retirement) if t.get('name') == 'Refuse automatic retirement while the direct agent can accept work')
assert admission < includes[0] and 'ansible.builtin.assert' in retirement[admission], 'refuse active admission before inspecting Docker'
print('Slurm-only CI policy checks passed')
PY
