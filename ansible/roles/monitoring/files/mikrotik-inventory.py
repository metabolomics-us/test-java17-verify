#!/usr/bin/env python3
"""Read-only RouterOS inventory, published atomically for node_exporter.

Uses an explicitly configured account for fixed read-only commands. Failed collection removes that router's
inventory from the current snapshot and emits up=0; it never retains old leases
as current observations. The publication timestamp exposes a stopped timer.
"""

import argparse
import os
from pathlib import Path
import re
import tempfile
import time


def command(client, query):
    """Require a complete command, including exit status; never accept a timeout."""
    _, stdout, stderr = client.exec_command(query, timeout=15)
    try:
        body = stdout.read().decode("utf-8", errors="strict")
        error = stderr.read()
        if stdout.channel.recv_exit_status() != 0 or error:
            raise RuntimeError("RouterOS command failed")
        if any(line.lstrip().startswith(("failure:", "bad command", "syntax error"))
               for line in body.splitlines()):
            raise RuntimeError("RouterOS rejected command")
        return body
    finally:
        stdout.channel.close()


def rows(body):
    result = []
    for line in body.splitlines():
        line = line.strip()
        if not line or line.startswith(("#", ";", "Flags:", "Columns:")):
            continue
        pairs = re.findall(r'([\w-]+)=("(?:[^"\\]|\\.)*"|\S+)', line)
        if not pairs:
            # RouterOS row indexes/flags may precede fields, but a nonempty
            # response with no fields must not silently become an empty list.
            raise ValueError("Unrecognized RouterOS inventory output")
        result.append({key: value[1:-1] if value.startswith('"') else value
                       for key, value in pairs})
    return result


def collect(client, identity):
    observed = command(client, "/system identity print").strip()
    if not re.search(r"(?m)^\s*name:\s*" + re.escape(identity) + r"\s*$", observed):
        raise ValueError("Router identity does not match configured target")
    return {
        "leases": rows(command(client, "/ip dhcp-server lease print terse without-paging")),
        "neighbors": rows(command(client, "/ip neighbor print terse without-paging")),
    }


def connect(host, password, known_hosts, sock=None, username="monitor"):
    import paramiko  # Provided by the existing monitoring role's package.

    client = paramiko.SSHClient()
    client.load_host_keys(known_hosts)
    client.set_missing_host_key_policy(paramiko.RejectPolicy())
    try:
        client.connect(host, username=username, password=password, sock=sock,
                       timeout=8, banner_timeout=8, auth_timeout=8,
                       # Pinning an RSA public key otherwise makes Paramiko try
                       # the SHA-1 ssh-rsa signature first. RouterOS supports
                       # RSA SHA-2; retain the same key without weakening RHEL.
                       disabled_algorithms={"keys": ["ssh-rsa"]},
                       allow_agent=False, look_for_keys=False)
    except Exception:
        client.close()
        raise
    return client


def gather(env):
    """SAC uses the previously established read-only tunnel through MAIN."""
    result = {"MAIN_ROUTER": None}
    sac = env.get("SAC_HOST", "")
    if sac:
        result["SAC-1308"] = None
    main = None
    try:
        main = connect(env["ROUTER_HOST"], env["ROUTER_PASS"], env["ROUTER_KNOWN_HOSTS"],
                       username=env.get("ROUTER_USER", "monitor"))
        result["MAIN_ROUTER"] = collect(main, "MAIN_ROUTER")
    except Exception:
        # Do not log credentials, command output, or target inventories.
        if main is not None:
            main.close()
            main = None
    if main is not None and sac:
        nested = None
        channel = None
        try:
            channel = main.get_transport().open_channel(
                "direct-tcpip", (sac, 22), ("127.0.0.1", 0), timeout=8)
            nested = connect(sac, env["ROUTER_PASS"], env["ROUTER_KNOWN_HOSTS"], channel,
                             username=env.get("ROUTER_USER", "monitor"))
            result["SAC-1308"] = collect(nested, "SAC-1308")
        except Exception:
            pass
        finally:
            if nested is not None:
                nested.close()
            if channel is not None:
                channel.close()
    if main is not None:
        main.close()
    return result


def esc(value):
    return str(value).replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def metric(name, labels, value):
    return name + "{" + ",".join(f'{k}="{esc(v)}"' for k, v in labels.items()) + "} " + str(value)


def render(inventory, now):
    families = {
        "mikrotik_up": "Whether the current read-only inventory collection succeeded.",
        "mikrotik_inventory_collection_timestamp_seconds": "Last completed inventory collection attempt.",
        "mikrotik_dhcp_lease": "A DHCP registration; not proof of online reachability.",
        "mikrotik_neighbor": "A discovered RouterOS neighbor adjacency.",
        "mikrotik_dhcp_leases": "Number of DHCP registrations per router, including zero.",
        "mikrotik_neighbor_entries": "Number of neighbor adjacencies per router, including zero.",
    }
    out = [line for name, help_text in families.items()
           for line in (f"# HELP {name} {help_text}", f"# TYPE {name} gauge")]
    for router, data in sorted(inventory.items()):
        base = {"router": router}
        out += [metric("mikrotik_up", base, int(data is not None)),
                metric("mikrotik_inventory_collection_timestamp_seconds", base, now)]
        if data is None:
            continue
        out += [metric("mikrotik_dhcp_leases", base, len(data["leases"])),
                metric("mikrotik_neighbor_entries", base, len(data["neighbors"]))]
        for lease in data["leases"]:
            labels = dict(base, server=lease.get("server", ""), ip=lease.get("address", ""),
                          mac=lease.get("mac-address", ""), host=lease.get("host-name", ""),
                          status=lease.get("status", ""))
            out.append(metric("mikrotik_dhcp_lease", labels, 1))
        for neighbor in data["neighbors"]:
            labels = dict(base, identity=neighbor.get("identity", ""),
                          address=neighbor.get("address", neighbor.get("address4", "")),
                          mac=neighbor.get("mac-address", ""), board=neighbor.get("board", ""),
                          interface=neighbor.get("interface", ""))
            out.append(metric("mikrotik_neighbor", labels, 1))
    return "\n".join(dict.fromkeys(out)) + "\n"


def publish(path, text):
    path = Path(path)
    fd, temporary = tempfile.mkstemp(prefix=".mikrotik-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            stream.write(text)
            stream.flush()
            os.fchmod(stream.fileno(), 0o644)
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prom", required=True)
    args = parser.parse_args()
    inventory = gather(os.environ)
    publish(args.prom, render(inventory, time.time()))
    return int(any(value is None for value in inventory.values()))


if __name__ == "__main__":
    raise SystemExit(main())
