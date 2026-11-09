#!/usr/bin/env python3
"""docker-address-policy.py -- the daemon.json address decision, offline-testable.

    --emit verdict   print what the policy would do (and refuse, exit 3)
    --emit merged    print ONLY the merged JSON, for `copy: content:` to install

Why this is a script and not Jinja inside the role: the interesting behaviour is
a decision over three inputs -- what daemon.json already says, what docker0
currently is, and what this checkout asks for -- and a Jinja expression inside a
task cannot be tested without a host. scripts/test-docker-address-pools.sh runs
every case below against a temp file, in CI, with no host and no Docker.

The policy:

  1. MERGE, never replace. daemon.json on these hosts already carries keys this
     role knows nothing about (an `nvidia` runtime entry, for one). Replacing
     the file to add two keys would take a GPU host's container runtime out with
     it. Any key other than the two we own is carried through untouched and
     reported on a `preserved` line.

  2. `default-address-pools` is ours to set. Docker's fallback once 172.17-31
     are used up is 192.168.0.0/16, which is where this cluster lives, so the
     pool has to be named and sized (see defaults/main.yml for the outage that
     produced this rule). Replacing a pool list that is already there is
     reported, not silent.

  3. `bip` is NOT set unless this host asks for it. docker0's address is a fact
     about a host, not a fleet constant: it is only applied when the bridge is
     created, so a pin that disagrees with the bridge that exists today does
     nothing now and moves the bridge at the next `systemctl restart docker`
     for any reason. Things outside this repository name docker0 by address
     (fry's IW_BASE, an nginx vhost on 172.17.0.1:8082), so a wrong pin presents
     as a broken integration weeks later, not as a failed converge.

  4. When a pin IS asked for, it must agree with the bridge that exists. If
     docker0 is up with a different CIDR, the answer is exit 3 and a message,
     not a write: the operator decides whether the bridge or the pin is wrong
     (--bip-force says the pin wins, and says so on stdout).

  5. Unparseable daemon.json is a refusal, never a rewrite. A daemon.json the
     daemon cannot parse stops Docker from starting at all; a role that
     "fixed" it by overwriting would be the outage.

Kept Python 3.6-compatible (no f-strings): the storage nodes' base image ships
platform-python 3.6 and this runs there, on the target, before Docker is touched.
"""

import argparse
import json
import os
import sys

MANAGED_KEYS = ("bip", "default-address-pools")


def load_existing(path):
    """(config_dict, error_string). Missing file is the empty-config case."""
    if not os.path.exists(path):
        return {}, ""
    try:
        with open(path, "r") as handle:
            raw = handle.read()
    except (IOError, OSError) as exc:
        return None, "unreadable: %s" % exc
    if not raw.strip():
        return {}, ""
    try:
        parsed = json.loads(raw)
    except ValueError as exc:
        return None, "unparseable: %s" % exc
    if not isinstance(parsed, dict):
        return None, "unparseable: top level is %s, not an object" % type(parsed).__name__
    return parsed, ""


def docker0_available(cidr_arg, lines):
    """Normalise `ip -o -f inet addr show docker0` output to a CIDR, or '' if absent.

    The caller passes either the CIDR directly (--docker0) or the raw command
    output; both arrive as strings. Field 4 of `ip -o` output is inet <a.b.c.d/len>.
    """
    if cidr_arg is not None:
        return cidr_arg.strip()
    for line in lines or []:
        fields = line.split()
        for index, field in enumerate(fields):
            if field == "inet" and index + 1 < len(fields):
                return fields[index + 1].strip()
    return ""


def build(existing, pool_base, pool_size, bip):
    """The merged config. `bip` empty means: leave whatever is there, alone."""
    merged = dict(existing)
    merged["default-address-pools"] = [{"base": pool_base, "size": int(pool_size)}]
    if bip:
        merged["bip"] = bip
    return merged


def bridge_is_absent(text):
    """True when `ip` says the interface is simply not there (as opposed to the
    command failing for some other reason, which proves nothing)."""
    lowered = (text or "").lower()
    return ("cannot find device" in lowered
            or ("docker0" in lowered and "no such file" in lowered))


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--daemon-json", required=True, metavar="PATH")
    parser.add_argument("--docker0", default=None, metavar="CIDR",
                        help="docker0's current CIDR, or empty when the bridge does not exist")
    parser.add_argument("--docker0-output", default=None, metavar="TEXT",
                        help="raw `ip -o -f inet addr show docker0` output, parsed instead of --docker0")
    parser.add_argument("--bip", default="", metavar="CIDR",
                        help="pin for docker0; empty (the default) leaves the key alone")
    parser.add_argument("--bip-force", action="store_true",
                        help="let --bip win even when docker0 disagrees")
    parser.add_argument("--pool-base", required=True, metavar="CIDR")
    parser.add_argument("--pool-size", required=True, type=int)
    parser.add_argument("--ip-rc", type=int, default=0,
                        help="exit status of the `ip` command that was asked; non-zero means the"
                             " bridge could not be read, which is NOT the same as no bridge")
    parser.add_argument("--emit", choices=["verdict", "merged"], default="verdict")
    args = parser.parse_args(argv)

    existing, error = load_existing(args.daemon_json)
    if error:
        print("refuse daemon_json_%s (%s)" % (error, args.daemon_json))
        print("        leave the file alone and fix it by hand: Docker will not start at all")
        print("        on a daemon.json it cannot parse, so this role never rewrites a broken one.")
        return 3

    current_bip = existing.get("bip", "")
    existing_pools = existing.get("default-address-pools", [])
    docker0 = docker0_available(args.docker0,
                                args.docker0_output.splitlines() if args.docker0_output else [])

    if args.emit == "merged":
        sys.stdout.write(json.dumps(build(existing, args.pool_base, args.pool_size, args.bip),
                                    indent=2, sort_keys=True) + "\n")
        return 0

    print("pools base=%s size=%d" % (args.pool_base, args.pool_size))
    if existing_pools:
        print("pools replaced previous=%s" % json.dumps(existing_pools, sort_keys=True))

    # "preserved" means "a key that was already there and that this run does not
    # write". bip counts as preserved whenever no pin was asked for: leaving it
    # alone is the safe answer, but it is a key this role does not own, and the
    # operator reading the run should see that.
    not_written = set(MANAGED_KEYS) - ({"bip"} if not args.bip else set())
    preserved = sorted(key for key in existing if key not in not_written)
    print("preserved %s" % (",".join(preserved) if preserved else "nothing (no other keys)"))

    if not args.bip:
        if current_bip:
            print("bip existing=%s action=kept (not managed by this role)" % current_bip)
        else:
            print("bip none action=absent (docker0 keeps its own default)")
        print("ok")
        return 0

    # "I could not read docker0" must not be mistaken for "there is no docker0".
    # A pin applied on that assumption is a bridge move waiting for the next
    # restart, so an unreadable host stops the run like a mismatch does.
    if args.ip_rc != 0 and not bridge_is_absent(args.docker0_output or "") and not args.bip_force:
        print("refuse docker0_unreadable ip_rc=%d requested=%s" % (args.ip_rc, args.bip))
        print("        this host could not answer `ip -o -f inet addr show docker0`, so the")
        print("        pin cannot be checked against the bridge that exists. Read it by hand,")
        print("        or set docker_networks_bip_force=true once you know the answer.")
        return 3

    if docker0 and docker0 != args.bip:
        if not args.bip_force:
            print("refuse bip_mismatch docker0=%s requested=%s" % (docker0, args.bip))
            print("        the pin would take effect the next time Docker restarts for any")
            print("        reason, moving a bridge that things outside this repository may")
            print("        name by address. Decide which is wrong: fix the pin (host_vars/")
            print("        <this host>.yml), or say --bip-force / docker_networks_bip_force=true")
            print("        if the bridge is meant to move, while Docker is down on purpose.")
            return 3
        print("bip requested=%s docker0=%s action=forced (the bridge moves on the next restart)"
              % (args.bip, docker0))
    elif docker0:
        print("bip requested=%s docker0=%s action=agrees" % (args.bip, docker0))
    else:
        print("bip requested=%s docker0=absent action=set (bridge does not exist yet)" % args.bip)
    print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
