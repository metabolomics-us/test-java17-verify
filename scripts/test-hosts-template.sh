#!/usr/bin/env bash
#
# test-hosts-template.sh -- offline render test for roles/common/templates/hosts.j2 with the
# REAL group_vars/all/main.yml. Asserts every cluster node still gets its line and that the
# shared PostgreSQL host (hazy) is pinned: campus resolver 128.120.136.129 answers SERVFAIL
# for it and .133 times out, so each resolver lookup costs ~3s, which Woodpecker paid on
# every new DB connection (2026-11-15).
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"

python3 - "$ROOT" <<'PY'
import ipaddress, sys
import jinja2, yaml

root = sys.argv[1]
yaml.SafeLoader.add_constructor("!vault", lambda loader, node: "<vaulted>")
gv = yaml.safe_load(open(f"{root}/ansible/group_vars/all/main.yml"))
env = jinja2.Environment(undefined=jinja2.StrictUndefined)
out = env.from_string(open(f"{root}/ansible/roles/common/templates/hosts.j2").read()).render(**gv)

fail = 0
def check(ok, msg):
    global fail
    print(("  ok: " if ok else "  FAIL: ") + msg)
    fail |= not ok

entries = {}
for line in out.splitlines():
    f = line.split("#", 1)[0].split()
    if f:
        ipaddress.ip_address(f[0])
        for name in f[1:]:
            if not name.startswith("localhost"):  # v4 and v6 loopback both carry it
                check(name not in entries, f"{name} appears once")
            entries[name] = f[0]

for n in gv["cluster_nodes"]:
    check(entries.get(n["name"]) == n["ip"], f"cluster node {n['name']} -> {n['ip']}")
check(entries.get("hazy.fiehnlab.ucdavis.edu") == "128.120.143.31", "hazy FQDN pinned to 128.120.143.31")
check(entries.get("hazy") == "128.120.143.31", "hazy short name pinned")
sys.exit(fail)
PY
