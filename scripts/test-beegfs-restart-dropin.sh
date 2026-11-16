#!/usr/bin/env bash
# test-beegfs-restart-dropin.sh — static checks that the storage role keeps the BeeGFS server
# units self-restarting (2026-11-14: beegfs-storage exited 0 on kvm-node-10, Restart=no left it
# down ~44 h). No mocks: parses the real role YAML and renders the real drop-in content.
# Picked up by scripts/test-all.sh by glob.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

out=$(python3 - <<'PY'
import yaml
tasks = yaml.safe_load(open("ansible/roles/storage/tasks/main.yml"))
t = next((t for t in tasks if t.get("name", "").startswith("Restart-always drop-in")), None)
if t is None:
    print("MISSING task"); raise SystemExit
c = t["ansible.builtin.copy"]
print("loop-meta" if "beegfs-meta" in t["loop"] and "beegfs-storage" in t["loop"] else "loop-bad")
print("dest-ok" if c["dest"].startswith("/etc/systemd/system/{{ item }}.service.d/") and c["dest"].endswith(".conf") else "dest-bad")
body = c["content"]
# Parse the rendered drop-in as systemd does (sections matter: StartLimitIntervalSec
# is a [Unit] key on systemd 252; in [Service] it would be ignored).
import configparser
cp = configparser.ConfigParser(interpolation=None, strict=False)
cp.optionxform = str
cp.read_string(body)
for sec, k, v in (("Service", "Restart", "always"), ("Service", "RestartSec", "10s"), ("Unit", "StartLimitIntervalSec", "0")):
    print(("has " if cp.get(sec, k, fallback=None) == v else "lacks ") + f"{k}={v}")
print("no-on-failure" if cp.get("Service", "Restart", fallback="") != "on-failure" else "on-failure-present")
i = tasks.index(t)
print("flush-after-copy" if (tasks[i + 1].get("ansible.builtin.meta") or tasks[i + 1].get("meta")) == "flush_handlers" else "no-flush-after-copy")
print("notify-reload" if t.get("notify") == "Reload systemd" else "notify-bad")
print("no-restart-state" if "restarted" not in str(t) else "restarts-daemon")
h = yaml.safe_load(open("ansible/roles/storage/handlers/main.yml"))
r = next((x for x in h if x["name"] == "Reload systemd"), None)
print("handler-reload-only" if r and r["ansible.builtin.systemd"] == {"daemon_reload": True} else "handler-bad")
print("dirs" if any(x.get("name", "").startswith("Drop-in directories") for x in tasks) else "dirs-missing")
PY
)
for k in loop-meta dest-ok "has Restart=always" "has RestartSec=10s" "has StartLimitIntervalSec=0" no-on-failure notify-reload no-restart-state handler-reload-only dirs flush-after-copy; do
  if printf '%s\n' "$out" | grep -qx "$k"; then ok "$k"; else bad "$k (got: $(echo "$out" | tr '\n' ' '))"; fi
done
if grep -q "10-restart-always.conf" docs/runbooks/operations.md && grep -q "2026-11-14" docs/runbooks/operations.md; then ok "runbook documents the incident + drop-in"; else bad "runbook missing incident note"; fi

if [ "$fail" -eq 0 ]; then echo PASS; else echo FAILED; exit 1; fi
