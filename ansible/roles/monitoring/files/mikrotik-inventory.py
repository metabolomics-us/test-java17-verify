#!/usr/bin/env python3
"""Collect DHCP leases / ARP / neighbors / routes from the MikroTik routers and emit:
  --map   docs/NETWORK-MAP.md   (human network map + device registry)
  --prom  <file>.prom           (Prometheus textfile metrics for Grafana)
  --json  inventory.json

Credentials come from the environment (never the repo):
  ROUTER_USER / ROUTER_PASS         MAIN_ROUTER (192.168.50.1) + nested SAC-1308
  FRY_USER (default ROUTER_USER) / FRY_PASS   fry-router 192.168.137.1  (optional)
A read-only RouterOS user is recommended for the automated collector.

Reachability: MAIN + SAC-1308 are reached from the monitoring host through MAIN_ROUTER;
the fry-router is only reachable from the fry-admin net, so on the central host FRY_* is
omitted and the fry-router is collected by a copy running on fry (see GRAFANA-MONITORING.md).

Requires paramiko. Read-only on the devices.
"""
import os, sys, json, re, time, paramiko

MAIN = os.environ.get("ROUTER_HOST", "192.168.50.1")
RU = os.environ["ROUTER_USER"]
RP = os.environ["ROUTER_PASS"]
FRY = os.environ.get("FRY_HOST", "192.168.137.1")
FU = os.environ.get("FRY_USER", RU)
FP = os.environ.get("FRY_PASS")           # omit to skip fry-router
SAC = os.environ.get("SAC_HOST", "10.10.22.2")


def ex(t, c, to=40):
    s = t.open_session(); s.settimeout(to); s.exec_command(c); o = b""
    while True:
        try:
            d = s.recv(65536)
        except Exception:
            break
        if not d:
            break
        o += d
    s.close()
    return o.decode(errors="replace")


def terse(t, cmd):
    rows = []
    for line in ex(t, cmd + " terse").splitlines():
        line = line.strip()
        if not line or line[0] in "#;":
            continue
        m = re.search(r"[\w-]+=", line)
        if not m:
            continue
        d = {k: v.strip('"') for k, v in re.findall(r'([\w-]+)=("[^"]*"|\S+)', line[m.start():])}
        if d:
            rows.append(d)
    return rows


def ifaces(t):
    # clean per-interface counters for RUNNING interfaces: name|rx|tx (works on all routers)
    script = (':foreach i in=[/interface find where running=yes] do={'
              ':put ([/interface get $i name]."|".[/interface get $i "rx-byte"]'
              '."|".[/interface get $i "tx-byte"])}')
    rows = []
    for line in ex(t, script).splitlines():
        p = line.strip().split("|")
        if len(p) == 3 and p[1].isdigit() and p[2].isdigit():
            rows.append({"name": p[0], "rx": p[1], "tx": p[2]})
    return rows


def collect(t, name):
    return {"identity": name, "resource": ex(t, "/system resource print").strip(),
            "addresses": terse(t, "/ip address print"),
            "dhcp_leases": terse(t, "/ip dhcp-server lease print"),
            "arp": terse(t, "/ip arp print"),
            "neighbors": terse(t, "/ip neighbor print"),
            "routes": terse(t, "/ip route print"),
            "ifaces": ifaces(t)}


def connect(host, user, pw):
    t = paramiko.Transport((host, 22)); t.start_client(timeout=20); t.auth_password(user, pw)
    return t


def gather():
    inv = {}
    rt = connect(MAIN, RU, RP)
    inv["MAIN_ROUTER"] = collect(rt, "MAIN_ROUTER")
    try:
        ch = rt.open_channel("direct-tcpip", (SAC, 22), ("127.0.0.1", 0))
        st = paramiko.Transport(ch); st.start_client(timeout=20); st.auth_password(RU, RP)
        inv["SAC-1308"] = collect(st, "SAC-1308"); st.close()
    except Exception as e:
        sys.stderr.write("SAC-1308 skipped: %s\n" % e)
    rt.close()
    if FP:
        try:
            f = connect(FRY, FU, FP); inv["fiehnlab-gw"] = collect(f, "fiehnlab-gw"); f.close()
        except Exception as e:
            sys.stderr.write("fry-router skipped: %s\n" % e)
    return inv


def esc(s):
    return str(s).replace("\\", "\\\\").replace('"', '\\"')


def to_prom(inv):
    out = ["# HELP mikrotik_dhcp_lease A DHCP lease (registered device). value=1",
           "# TYPE mikrotik_dhcp_lease gauge",
           "# HELP mikrotik_neighbor A MikroTik/LLDP neighbor. value=1",
           "# TYPE mikrotik_neighbor gauge",
           "# HELP mikrotik_dhcp_leases_total leases per server", "# TYPE mikrotik_dhcp_leases_total gauge",
           "# HELP mikrotik_up 1 if the collector reached this device", "# TYPE mikrotik_up gauge",
           "# HELP mikrotik_iface_rx_bytes_total interface RX bytes", "# TYPE mikrotik_iface_rx_bytes_total counter",
           "# HELP mikrotik_iface_tx_bytes_total interface TX bytes", "# TYPE mikrotik_iface_tx_bytes_total counter"]
    for r, d in inv.items():
        out.append('mikrotik_up{router="%s"} 1' % esc(r))
        for i in d.get("ifaces", []):
            out.append('mikrotik_iface_rx_bytes_total{router="%s",iface="%s"} %s' % (esc(r), esc(i["name"]), i["rx"]))
            out.append('mikrotik_iface_tx_bytes_total{router="%s",iface="%s"} %s' % (esc(r), esc(i["name"]), i["tx"]))
        per = {}
        for l in d["dhcp_leases"]:
            per[l.get("server", "?")] = per.get(l.get("server", "?"), 0) + 1
            out.append('mikrotik_dhcp_lease{router="%s",server="%s",ip="%s",mac="%s",host="%s",status="%s",static="%s"} 1' % (
                esc(r), esc(l.get("server", "")), esc(l.get("address", "")), esc(l.get("mac-address", "")),
                esc(l.get("host-name", "") or l.get("comment", "")), esc(l.get("status", "")),
                "true" if l.get("dynamic", "true") == "false" else "false"))
        for srv, n in per.items():
            out.append('mikrotik_dhcp_leases_total{router="%s",server="%s"} %d' % (esc(r), esc(srv), n))
        for nb in d["neighbors"]:
            out.append('mikrotik_neighbor{router="%s",identity="%s",address="%s",mac="%s",board="%s",interface="%s"} 1' % (
                esc(r), esc(nb.get("identity", "")), esc(nb.get("address", nb.get("address4", ""))),
                esc(nb.get("mac-address", "")), esc(nb.get("board", "")), esc(nb.get("interface", ""))))
    return "\n".join(out) + "\n"


def rv(res, key):
    m = re.search(key + r":\s*(.+)", res)
    return m.group(1).strip() if m else "?"


def to_map(inv):
    o = ["# Live network map & device registry\n",
         "Generated %s by `scripts/mikrotik-inventory.py`.\n" % time.strftime("%Y-%m-%d %H:%M %Z"),
         "## Summary\n",
         "| Router | Model | OS | DHCP leases | ARP | Neighbors | Routes |",
         "|--------|-------|----|-------------|-----|-----------|--------|"]
    for r, d in inv.items():
        o.append("| %s | %s | %s | %d | %d | %d | %d |" % (r, rv(d["resource"], "board-name"),
                 rv(d["resource"], "version"), len(d["dhcp_leases"]), len(d["arp"]),
                 len(d["neighbors"]), len(d["routes"])))
    for r, d in inv.items():
        o += ["\n---\n\n## %s\n" % r]
        srvs = {}
        for l in d["dhcp_leases"]:
            srvs.setdefault(l.get("server", "?"), []).append(l)
        if srvs:
            o.append("### Registered devices (DHCP leases)\n")
            for srv in sorted(srvs):
                o.append("**server `%s`** (%d):\n" % (srv, len(srvs[srv])))
                o.append("| IP | MAC | host-name | status |")
                o.append("|----|-----|-----------|--------|")
                for l in srvs[srv]:
                    o.append("| %s | %s | %s | %s |" % (l.get("address", ""), l.get("mac-address", ""),
                             l.get("host-name", "") or l.get("comment", ""), l.get("status", "")))
                o.append("")
        if d["neighbors"]:
            o.append("### MikroTik/LLDP neighbors\n| identity | address | board | interface |")
            o.append("|----------|---------|-------|-----------|")
            for n in d["neighbors"]:
                o.append("| %s | %s | %s | %s |" % (n.get("identity", ""),
                         n.get("address", n.get("address4", "")), n.get("board", ""), n.get("interface", "")))
            o.append("")
    return "\n".join(o)


if __name__ == "__main__":
    inv = gather()
    args = sys.argv[1:]
    if "--json" in args:
        json.dump(inv, open("inventory.json", "w"), indent=2)
    if "--prom" in args:
        i = args.index("--prom"); dest = args[i + 1]
        tmp = dest + ".tmp"; open(tmp, "w").write(to_prom(inv)); os.replace(tmp, dest)
    if "--map" in args:
        i = args.index("--map"); dest = args[i + 1] if i + 1 < len(args) and not args[i+1].startswith("-") else "docs/NETWORK-MAP.md"
        open(dest, "w").write(to_map(inv))
    if not args:
        print(to_map(inv))
