#!/usr/bin/env bash
#
# test-firewall-cluster-zone.sh -- offline render test for the head's cluster-fabric
# firewalld zone. Renders roles/head/templates/firewalld-cluster.xml.j2 with the REAL
# group_vars/all/main.yml and asserts: the zone is default-deny and binds the cluster NIC;
# every port the nodes need is allowed; the ports that must never face the compute nodes
# (where pull-request code runs) are absent; the head role no longer binds the NIC to
# 'trusted'; and srun's callback range is pinned in slurm.conf, allowed by the zone, and
# clear of the kernel's ephemeral range.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"

python3 - "$ROOT" <<'PY'
import re, sys, xml.etree.ElementTree as ET
import jinja2, yaml

root = sys.argv[1]
# Inline-vaulted values are never decrypted here (no vault password in CI).
yaml.SafeLoader.add_constructor("!vault", lambda loader, node: "<vaulted>")
gv = yaml.safe_load(open(f"{root}/ansible/group_vars/all/main.yml"))
gv["ansible_managed"] = "ansible-managed"
env = jinja2.Environment(undefined=jinja2.StrictUndefined)

def render(s, rounds=3):
    # group_vars values may themselves be templates ("{{ slurm_srun_port_range }}").
    for _ in range(rounds):
        s = env.from_string(s).render(**gv)
    return s

fail = 0
def check(ok, msg):
    global fail
    print(("  ok: " if ok else "  FAIL: ") + msg)
    fail |= not ok

xml = render(open(f"{root}/ansible/roles/head/templates/firewalld-cluster.xml.j2").read())
z = ET.fromstring(xml)
check(z.get("target") == "default", "zone target is 'default' (reject unlisted, answer ICMP)")
ifaces = [i.get("name") for i in z.findall("interface")]
check(ifaces == [gv["head_cluster_nic"]], f"zone binds exactly the cluster NIC ({ifaces})")
check(not z.findall("source"), "zone has no <source> binding (would capture fabric IPs on the campus NIC)")
check(z.find("forward") is None, "no intra-zone forwarding")
services = {s.get("name") for s in z.findall("service")}
ports = {(p.get("port"), p.get("protocol")) for p in z.findall("port")}

for s in ["ssh", "ntp", "dhcp", "proxy-dhcp", "tftp"]:
    check(s in services, f"service {s} allowed")
for p in [("6817", "tcp"), ("6819", "tcp"), ("8008", "tcp"), ("8008", "udp"),
          ("8004", "tcp"), ("8004", "udp"), ("9873", "tcp"), ("8000", "tcp"), ("5432", "tcp")]:
    check(p in ports, f"port {p[0]}/{p[1]} allowed")

def covered(port, proto):
    for pp, pr in ports:
        if pr != proto:
            continue
        lo, _, hi = pp.partition("-")
        if int(lo) <= port <= int(hi or lo):
            return True
    return False

for port in [9100, 9341, 8006, 3306, 8080, 8081, 8090, 8100, 111, 80, 443, 3000, 9090, 5433]:
    check(not covered(port, "tcp"), f"tcp {port} NOT allowed")
check(not covered(111, "udp"), "udp 111 (rpcbind) NOT allowed")
check(not ({"http", "https", "cockpit", "nfs", "rpc-bind", "mountd", "mysql",
            "prometheus"} & services), f"no broad services ({sorted(services)})")

srun = render("{{ slurm_srun_port_range }}")
lo, hi = map(int, srun.split("-"))
check((srun, "tcp") in ports, f"SrunPortRange {srun}/tcp allowed")
check(lo > 60999 and hi <= 65535, f"SrunPortRange {srun} clear of ip_local_port_range 32768-60999")
slurm = open(f"{root}/ansible/roles/head/templates/slurm.conf.j2").read()
check(re.search(r"^SrunPortRange=\{\{ slurm_srun_port_range \}\}$", slurm, re.M) is not None,
      "slurm.conf pins SrunPortRange from slurm_srun_port_range")

net = "".join(open(f"{root}/ansible/roles/head/tasks/{f}").read()
              for f in ("network.yml", "firewall.yml"))
check(re.search(r"connection\.zone trusted", net) is None, "NM connection no longer pinned to trusted")
tasks = [t for f in ("network.yml", "firewall.yml")
         for t in yaml.safe_load(open(f"{root}/ansible/roles/head/tasks/{f}"))]
bad = [t["name"] for t in tasks
       if (t.get("ansible.posix.firewalld") or {}).get("zone") == "trusted"
       and t["ansible.posix.firewalld"].get("state") == "enabled"]
check(not bad, f"no task enables anything in the trusted zone ({bad})")

fwt = [t for t in yaml.safe_load(open(f"{root}/ansible/roles/head/tasks/firewall.yml"))]
check(not any((t.get("ansible.posix.firewalld") or {}).get("zone") == "public" for t in fwt),
      "firewall.yml never touches the public zone")
pb = yaml.safe_load(open(f"{root}/ansible/playbooks/head-firewall.yml"))
inc = [t["ansible.builtin.include_role"]["tasks_from"] for t in pb[0]["tasks"]
       if "ansible.builtin.include_role" in t]
check(inc == ["slurm-conf.yml", "firewall.yml"],
      f"head-firewall.yml converges only slurm-conf then firewall ({inc})")

sys.exit(1 if fail else 0)
PY
rc=$?
[ $rc -eq 0 ] && echo "test-firewall-cluster-zone: PASS" || echo "test-firewall-cluster-zone: FAIL"
exit $rc
