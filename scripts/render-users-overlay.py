#!/usr/bin/env python3
"""render-users-overlay.py — build a Warewulf overlay's passwd/group for cluster users.

Reads a JSON array of cluster users ({name,uid,comment,pubkeys}) on stdin, plus the compute
image's base passwd/group, and writes <out-dir>/etc/{passwd,group} = the base SYSTEM accounts
(uid/gid < 1000 or >= 65000) plus one line per cluster user. Auth is key-based, so no shadow is
written. Refuses (exit 2, writes nothing) if the base passwd has no uid-0 entry — a guard against
shipping a passwd that would strip root/system accounts from compute.
"""
import argparse, json, os, sys

SHELL = "/bin/bash"


def is_system(xid):
    return xid < 1000 or xid >= 65000


def parse_base(path, idfield):
    """Return (system_lines, names, ids) from a passwd/group file, keeping only system entries."""
    lines, names, ids = [], set(), set()
    with open(path) as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split(":")
            if len(parts) < 3:
                continue
            try:
                xid = int(parts[idfield])
            except ValueError:
                continue
            if is_system(xid):
                lines.append(line)
                names.add(parts[0])
                ids.add(xid)
    return lines, names, ids


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-passwd", required=True)
    ap.add_argument("--base-group", required=True)
    ap.add_argument("--out-dir", required=True)
    args = ap.parse_args()

    users = json.load(sys.stdin) or []

    pw_lines, pw_names, pw_ids = parse_base(args.base_passwd, 2)
    gr_lines, gr_names, gr_ids = parse_base(args.base_group, 2)

    # Guard: never ship a passwd without root.
    if 0 not in pw_ids:
        sys.stderr.write("refusing: base passwd has no uid-0 (root) entry\n")
        return 2

    for u in users:
        name, uid = u["name"], int(u["uid"])
        comment = u.get("comment", "")
        if name in pw_names or uid in pw_ids:
            continue  # collision with a system account — skip (add-user.sh prevents real dups)
        pw_lines.append(f"{name}:x:{uid}:{uid}:{comment}:/home/{name}:{SHELL}")
        if name not in gr_names and uid not in gr_ids:
            gr_lines.append(f"{name}:x:{uid}:")

    etc = os.path.join(args.out_dir, "etc")
    os.makedirs(etc, exist_ok=True)
    with open(os.path.join(etc, "passwd"), "w") as fh:
        fh.write("\n".join(pw_lines) + "\n")
    with open(os.path.join(etc, "group"), "w") as fh:
        fh.write("\n".join(gr_lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
