#!/usr/bin/env bash
#
# test-nginx-conf-d.sh — offline checks on the vhosts the nginx role ships.
#
# whiteale's /etc/nginx/conf.d/*.conf files are included into ONE http context,
# and nginx refuses the same scalar directive twice in one context. This is not
# theoretical. Adding the vhost for denoise.mcp.metabolomics.us on 2026-11-08,
# with `limit_req_status 429;` at http level the way flasheic-mcp.conf already
# sets it, produced:
#
#   nginx: [emerg] "limit_req_status" directive is duplicate in /etc/nginx/conf.d/flasheic-mcp.conf:41
#   nginx: configuration file /etc/nginx/nginx.conf test failed
#
# and a failed `nginx -t` is not a warning about the new vhost. The config does
# not load, so every vhost on that reverse proxy -- flasheic, grafana, s3,
# peakaboo, the default catch-all -- stops serving the next time nginx reloads.
# The new vhost was the least of it.
#
# CI here cannot see that. ops/ci/woodpecker-gates.sh says so in its own header:
# "NOT CHECKED HERE: anything that talks to a host. No playbook is run against
# the cluster, nginx -t is not available". There is no nginx binary in the gate
# image, so the rule nginx applies at load time is restated here, offline:
#
#   1. a scalar directive at http level (column 0, terminated by ';', not a block
#      opener) appears at most once across all of conf.d;
#   2. `limit_req_zone` is exempt from that, because zones are named and
#      repeatable -- but a zone NAME appears once, which is the same load failure
#      in a different costume;
#   3. both file:line locations of a violation are printed, because nginx's own
#      message names only the second file and sends you editing the wrong one.
#
# What this does NOT do is prove a vhost works. Nothing offline can; a directive
# this gate has never heard of can still be misspelled. Before converging a
# change to conf.d, ask the head:
#
#   sudo nginx -t && sudo systemctl reload nginx
#
# and then confirm the names that must keep answering still do:
#
#   for n in denoise.metabolomics.us denoise.mcp.metabolomics.us \
#            flasheic.mcp.metabolomics.us grafana.metabolomics.us; do
#     curl -sS -o /dev/null -w "$n %{http_code}\n" --max-time 10 "https://$n/"
#   done
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
CONF_D="$ROOT/ansible/roles/nginx/files/conf.d"

fail=0
say_ok(){ echo "  ok: $1"; }
say_fail(){ echo "  FAIL: $1"; fail=1; }

[ -d "$CONF_D" ] || { say_fail "no conf.d directory at $CONF_D"; exit 1; }

python3 - "$CONF_D" <<'PY'
import collections
import glob
import os
import re
import sys

conf_d = sys.argv[1]
files = sorted(glob.glob(os.path.join(conf_d, "*.conf")))

# Declared at column 0 and terminated by ';' -- that is the http context, because
# conf.d is included from nginx.conf's http block and anything nested is indented.
# Block openers (`upstream foo {`) are exempt: they are containers, and several are
# legal. So is `include`, which pulls in tls-common.inc / flasheic-admin.inc.
REPEATABLE = {"limit_req_zone": "zone="}

scalar = collections.defaultdict(list)      # directive -> ["file:line", ...]
zones = collections.defaultdict(list)       # zone name -> ["file:line", ...]
seen_repeatable = set()

for path in files:
    name = os.path.relpath(path, conf_d)
    for lineno, line in enumerate(open(path), 1):
        if line.startswith(("#", "\n", " ", "\t")):
            continue                        # comments and nested lines are not http level
        stmt = line.strip()
        if not stmt.endswith(";") or "{" in stmt:
            continue
        directive = stmt.split()[0]
        if directive in REPEATABLE:
            seen_repeatable.add(directive)
            for zone in re.findall(r"zone=([A-Za-z0-9_]+)", stmt):
                zones[zone].append("%s:%d" % (name, lineno))
            continue
        if directive == "include":
            continue
        scalar[directive].append("%s:%d" % (name, lineno))

print("  scanned %d conf.d files at http level: %s"
      % (len(files), ", ".join(sorted(scalar)) or "(none)"))

bad = 0
for directive, where in sorted(scalar.items()):
    if len(where) > 1:
        bad = 1
        print("  FAIL: `%s` is declared %d times in one http context: %s"
              % (directive, len(where), " and ".join(where)))
        print("        nginx will refuse to load this and say only: \"%s\" directive is "
              "duplicate in ...:%s (the LAST one it read)." % (directive, where[-1].split(":")[1]))
        print("        Set it once. Whoever needs it inherits it; the http level is shared "
              "by every vhost on this host.")

for zone, where in sorted(zones.items()):
    if len(where) > 1:
        bad = 1
        print("  FAIL: zone `%s` is defined %d times: %s -- a duplicate zone name is also a "
              "load failure." % (zone, len(where), " and ".join(where)))

unused = set(REPEATABLE) - seen_repeatable
if unused:
    bad = 1
    print("  FAIL: allowlist is stale: %s never appears at http level, so it is exempting "
          "nothing. Drop it from REPEATABLE." % ", ".join(sorted(unused)))

sys.exit(bad)
PY
[ $? -eq 0 ] || fail=1

# The files this gate reads are only useful if the role actually ships them, and the
# nginx role ships files/conf.d/ wholesale with purge enabled: a vhost that exists
# only under /etc/nginx/conf.d on the head is deleted by the next converge. So every
# live conf.d name in the tree must be a file the copy task can find -- checked here
# as "the directory is not empty and every *.conf parses as braces-balanced text",
# which catches the truncation a bad copy-paste leaves behind.
for f in "$CONF_D"/*.conf; do
  base="$(basename "$f")"
  opens=$(grep -o -- "{" "$f" | wc -l)
  closes=$(grep -o -- "}" "$f" | wc -l)
  if [ "$opens" -ne "$closes" ]; then
    say_fail "$base has $opens '{' but $closes '}' -- nginx will not load it"
  fi
done
[ "$fail" -eq 0 ] && say_ok "every shipped conf.d file has balanced braces"

if [ "$fail" -ne 0 ]; then
  echo "test-nginx-conf-d.sh: FAILED"
  exit 1
fi
echo "test-nginx-conf-d.sh: ok"
