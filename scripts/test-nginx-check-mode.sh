#!/usr/bin/env bash
# test-nginx-check-mode.sh -- `ansible-playbook --tags nginx --check` must not
# die at the conf.d refusal assert. The planner (ansible.builtin.script) is
# skipped in check mode unless it opts out, leaving nginx_conf_d_plan without
# stdout_lines. The planner is read-only, so it must set check_mode: false; the
# removal task must NOT (it has to stay a no-op under --check). Static check of
# the real task YAML, no mocks.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
python3 - <<'PY'
import sys, yaml
tasks = yaml.safe_load(open("ansible/roles/nginx/tasks/main.yml"))
names = [t.get("name") for t in tasks]
by = {t.get("name"): t for t in tasks}
bad = 0
def chk(name, want):
    global bad
    if names.count(name) != 1:
        print(f"  FAIL: {name}: expected exactly one task, found {names.count(name)}")
        bad = 1
        return
    got = by[name].get("check_mode")
    ok = got is False if want is False else got is not False
    print(f"  {'ok' if ok else 'FAIL'}: {name}: check_mode={got!r}")
    bad |= not ok
chk("Plan conf.d removals (never delete a vhost this role does not ship)", False)
chk("Remove unmanaged conf.d files", True)
chk("Ship conf.d", True)
sys.exit(bad)
PY
rc=$?
[ $rc -eq 0 ] && echo "test-nginx-check-mode.sh: ok" || echo "test-nginx-check-mode.sh: FAILED"
exit $rc
