#!/usr/bin/env bash
# test-nginx-purge-plan-cmd.sh -- no command string in the roles may carry a
# newline into /bin/sh. A more-indented line inside a `>-` folded scalar keeps
# its newline, so the nginx conf.d purge planner ran `--live ...` as a second
# shell command (rc 127) on its first real converge. No mocks: loads the real
# task YAML the way Ansible does and inspects the strings it would hand to sh.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
python3 - "$@" <<'PY'
import glob, re, sys, yaml
mods = ("ansible.builtin.script", "script", "ansible.builtin.shell", "shell",
        "ansible.builtin.command", "command")
bad = []
def walk(tasks, f):
    for t in tasks or []:
        if not isinstance(t, dict):
            continue
        for k in ("block", "rescue", "always"):
            walk(t.get(k), f)
        for m in mods:
            v = t.get(m)
            cmd = v.get("cmd") if isinstance(v, dict) else v
            # shell bodies are scripts (`|` blocks) and may span lines on purpose;
            # only single-command strings from FOLDED scalars must stay one line.
            # A newline INSIDE {{ ... }} is Jinja whitespace and never reaches sh.
            outside = re.sub(r"\{\{.*?\}\}", "J", cmd, flags=re.S) if isinstance(cmd, str) else ""
            if "\n" in outside.strip() and m.endswith(("script", "command")):
                bad.append(f"{f}: {t.get('name', '?')}")
files = sys.argv[1:] or sorted(glob.glob("ansible/roles/*/tasks/*.yml") + glob.glob("ansible/roles/*/handlers/*.yml"))
for f in files:
    walk(yaml.safe_load(open(f)), f)
if bad:
    print("  FAIL: command/script strings with an embedded newline:\n    " + "\n    ".join(bad))
    sys.exit(1)
print("  ok: no command/script string carries a newline into the shell")
PY
rc=$?
[ $rc -eq 0 ] && echo PASS || echo FAILED
exit $rc
