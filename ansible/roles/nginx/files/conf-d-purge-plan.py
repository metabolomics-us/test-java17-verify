#!/usr/bin/env python3
"""conf-d-purge-plan.py — decide what `nginx_conf_d_purge` may delete, and say no otherwise.

usage: conf-d-purge-plan.py (--managed-dir DIR | --managed NAME ... ) [--live PATH ...] [--allow NAME ...]

Reads two lists the nginx role already collects -- the vhosts this role ships
(`files/conf.d`) and the vhosts actually live in /etc/nginx/conf.d -- and prints
one decision per live file:

    keep <path>      this role ships it; it is managed, leave it alone
    purge <path>     not shipped, but the operator declared it in nginx_conf_d_purge_allow
    refuse <path>    not shipped and not declared -> the role must NOT delete it

Exit 0 when there is nothing to refuse, 3 when there is, 2 on a bad invocation.
A non-zero exit here stops the role before its `file: state=absent` task runs.

Why a refusal is the default: purge exists to remove vhosts this role replaced,
and it is only safe while the role genuinely knows every file in the directory.
`defaults/main.yml` says as much -- "turning it on before [the live files were
captured] would have deleted four production vhosts" -- but that was a comment,
and on 2026-11-08 the head's converge tree was found to be 39 files behind
origin/main, including conf.d/denoise-mcp.conf. Converging from that tree would
have deleted the live denoise.mcp.metabolomics.us vhost and reloaded nginx. A
stale or partial checkout is an ordinary thing to have; deleting every service
behind it should not be the consequence.

Unmanaged files are therefore reported, never removed, until someone names them.
Only `*.conf` and `*.inc` are candidates at all, matching the role's find: nginx
loads `*.conf` from conf.d, and private includes are kept out of conf.d entirely,
so anything else (an editor backup like `mcp.conf.3321340.2026-10-22@15:33:30~`,
a stray README) is not a vhost and none of this business.
"""
import argparse
import os
import sys

VHOST_SUFFIXES = (".conf", ".inc")


def parse_args(argv):
    p = argparse.ArgumentParser(prog="conf-d-purge-plan.py", description=__doc__.split("\n")[1])
    p.add_argument("--managed-dir", help="directory the role ships vhosts from (role_path/files/conf.d)")
    p.add_argument("--managed", action="append", default=[], metavar="NAME",
                   help="a vhost name this role ships; repeatable")
    p.add_argument("--live", action="append", default=[], metavar="PATH",
                   help="a file found in the live conf.d; repeatable")
    p.add_argument("--allow", action="append", default=[], metavar="NAME",
                   help="an unmanaged name the operator has authorised deleting; repeatable")
    args = p.parse_args([a for a in argv if a != "--"])   # `--` is a readable separator for callers
    if not args.managed_dir and not args.managed:
        p.error("no managed vhosts given: pass --managed-dir or at least one --managed. "
                "An empty managed set would make every live vhost a candidate for deletion.")
    return args


def managed_names(args):
    names = set(args.managed)
    if args.managed_dir:
        if not os.path.isdir(args.managed_dir):
            raise SystemExit("conf-d-purge-plan.py: --managed-dir %s is not a directory" % args.managed_dir)
        for entry in os.listdir(args.managed_dir):
            if os.path.isfile(os.path.join(args.managed_dir, entry)):
                names.add(entry)
    return names


def plan(managed, live, allow):
    """Yield (decision, path) for every live file, sorted by path."""
    for path in sorted(set(live)):
        name = os.path.basename(path)
        if not name.endswith(VHOST_SUFFIXES):
            yield "keep", path                       # not something nginx loads from conf.d
        elif name in managed:
            yield "keep", path                       # this role owns it
        elif name in allow:
            yield "purge", path                      # declared by the operator
        else:
            yield "refuse", path


def main(argv):
    args = parse_args(argv)
    managed = managed_names(args)
    refused = []
    for decision, path in plan(managed, args.live, set(args.allow)):
        print("%s %s" % (decision, path))
        if decision == "refuse":
            refused.append(path)
    if refused:
        sys.stderr.write(
            "conf-d-purge-plan.py: refusing to delete %d unmanaged file(s) in conf.d: %s\n"
            % (len(refused), ", ".join(os.path.basename(p) for p in refused)))
        sys.stderr.write(
            "  Either ship each one as role files/conf.d/<name>, or -- if it really is meant to "
            "go -- declare its name in nginx_conf_d_purge_allow. Deleting it silently takes down "
            "whatever vhost it configures, and a converge tree that is simply behind will produce "
            "this list for files that are perfectly current.\n")
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
