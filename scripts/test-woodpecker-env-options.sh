#!/usr/bin/env bash
# test-woodpecker-env-options.sh — every WOODPECKER_* option this role writes has
# to be an option the pinned upstream build actually accepts.
#
# WHY. Ansible renders /etc/woodpecker/server.env from templates/server.env.j2 and
# the local agent's env from templates/local-agent.env.j2. Woodpecker reads those
# names once at start-up and ignores the ones it does not define -- no error, no
# log line, no failed unit. A version bump that renames or drops an option
# therefore looks completely successful while the setting quietly stops applying.
# This is the same class of failure as WOODPECKER_FORWARD_AUTH on a stock build
# (docs/runbooks/woodpecker-forward-auth.md), one level further down.
#
# HOW. scripts/capture-woodpecker-options.sh records, from the real upstream source
# at one tag, the option names the server binary defines, the ones the agent binary
# defines, and the settings-style WOODPECKER_* reads that live outside flags.go.
# This test reads the fixture for the version ansible/roles/woodpecker/defaults/main.yml
# pins and checks the templates against it. No network, no host, no ansible.
#
# Bumping Woodpecker is meant to fail this test until the new version's fixture is
# captured -- that is the point: the bump then carries proof that nothing we set
# stopped existing, instead of a version string and a hope.
#
#     scripts/capture-woodpecker-options.sh v3.20.1 \
#         scripts/fixtures/woodpecker-options-3.20.1.json
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEF="$ROOT/ansible/roles/woodpecker/defaults/main.yml"
SERVER_ENV="$ROOT/ansible/roles/woodpecker/templates/server.env.j2"
AGENT_ENV="$ROOT/ansible/roles/woodpecker/templates/local-agent.env.j2"
fail=0
ok(){ echo "  ok: $1"; }
no(){ echo "  FAIL: $1"; fail=1; }

[ -f "$DEF" ] || { echo "FAIL: $DEF missing"; exit 1; }
version=$(sed -n 's/^woodpecker_version:[ 	]*"\([^"]*\)".*/\1/p' "$DEF" | head -1)
agent_version=$(sed -n 's/^woodpecker_agent_version:[ 	]*"\([^"]*\)".*/\1/p' "$DEF" | head -1)
[ -n "$version" ] || { echo "FAIL: no woodpecker_version in $DEF"; exit 1; }
FIX="$ROOT/scripts/fixtures/woodpecker-options-${version}.json"

echo "--- pinned version: server=$version agent=$agent_version"
if [ -f "$FIX" ]; then
  ok "fixture for the pinned version exists ($(basename "$FIX"))"
else
  no "no fixture for the pinned version $version -- capture it:
       scripts/capture-woodpecker-options.sh v$version scripts/fixtures/woodpecker-options-${version}.json"
  echo "== cannot judge the options without the fixture"; exit 1
fi
if [ "$version" = "$agent_version" ]; then
  ok "agent pinned to the same version as the server (they speak gRPC)"
else
  no "server $version but agent $agent_version -- woodpecker-agent and woodpecker-server
       must move together; a version gap on the gRPC hop is not a supported pairing"
fi

# Options written to the server, minus the forward-auth family: that is the fork's
# own option set and must NOT be in an official-build fixture (see below).
check_template() {          # $1=file $2=fixture bucket for that binary $3=label
  python3 - "$FIX" "$1" "$2" "$3" <<'PY'
import json, re, sys
fix, tpl, bucket, label = sys.argv[1:5]
doc = json.load(open(fix))
flags = set(doc[bucket]); other = set(doc["other_env"])
fork_only = {"WOODPECKER_FORWARD_AUTH", "WOODPECKER_FORWARD_AUTH_HEADER",
             "WOODPECKER_FORWARD_AUTH_FORGE_TOKEN"}
written = set(re.findall(r'^WOODPECKER_[A-Z0-9_]+(?==)', open(tpl).read(), re.M))
bad, weak = [], []
for name in sorted(written - fork_only):
    if name in flags:
        continue
    if name in other:
        weak.append(name)
    else:
        bad.append(name)
print("CHECK\t%s\t%s\t%s" % (label, ",".join(bad), ",".join(weak)))
PY
}

echo "--- server.env.j2 options exist in upstream v$version"
res=$(check_template "$SERVER_ENV" server_flags server)
bad=$(cut -f3 <<<"$res"); weak=$(cut -f4 <<<"$res")
if [ -z "$bad" ]; then ok "every server option we write is defined upstream"; else
  no "server options upstream v$version does not define (silently ignored): $bad"; fi
if [ -n "$weak" ]; then
  echo "  note: matched outside cmd/server/flags.go (settings-style reads, worth a look on upgrade): $weak"
fi

echo "--- local-agent.env.j2 options exist in upstream v$version"
res=$(check_template "$AGENT_ENV" agent_flags agent)
bad=$(cut -f3 <<<"$res"); weak=$(cut -f4 <<<"$res")
if [ -z "$bad" ]; then ok "every agent option we write is defined upstream"; else
  no "agent options upstream v$version does not define (silently ignored): $bad"; fi
if [ -n "$weak" ]; then
  echo "  note: matched outside cmd/agent/core/flags.go: $weak"
fi

echo "--- the forward-auth family is fork-only (asserted against the official source)"
fa=$(python3 - "$FIX" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
every = set(doc["server_flags"]) | set(doc["agent_flags"]) | set(doc["other_env"])
fork = [n for n in ("WOODPECKER_FORWARD_AUTH", "WOODPECKER_FORWARD_AUTH_HEADER",
                    "WOODPECKER_FORWARD_AUTH_FORGE_TOKEN") if n in every]
print("PRESENT\t" + ",".join(fork) if fork else "ABSENT\t")
PY
)
case "$fa" in
  ABSENT*) ok "official build defines none of them, so only the fork can honour them" ;;
  *)       no "upstream v$version now defines $(cut -f2 <<<"$fa") -- the runbook and the
       capability gate may no longer need the fork: re-read
       docs/runbooks/woodpecker-forward-auth.md and scripts/woodpecker-server-capability.sh
       before trusting this fixture" ;;
esac

echo "--- image and binary pins"
# The unit files mount the SIF by name and the digest is what makes "which build
# served CI that night" answerable, so the image refs must stay digest-pinned and
# their comment must name the version being pinned.
pins=$(python3 - "$DEF" "$version" <<'PY'
import re, sys
d, ver = open(sys.argv[1]).read(), sys.argv[2]
for var in ("woodpecker_server_image", "woodpecker_agent_image"):
    m = re.search(r'^#\s+(docker\.io/\S+):(\S+)\n%s:\s*"([^"]+)"' % var, d, re.M)
    if not m:
        print("FAIL\t%s\tcomment line above the var is not '<repo>:<tag>'" % var); continue
    repo, tag, ref = m.group(1), m.group(2), m.group(3)
    if "@sha256:" not in ref or not re.search(r'@sha256:[0-9a-f]{64}$', ref):
        print("FAIL\t%s\tmust be pinned as <repo>@sha256:<64 hex>, got %s" % (var, ref))
    elif tag != "v" + ver:
        print("FAIL\t%s\tcomment names %s but woodpecker_version is %s" % (var, tag, ver))
    else:
        print("OK\t%s\t%s@%s (digest %s…)" % (var, repo, tag, ref.split('@sha256:')[1][:12]))
PY
)
while IFS=$'\t' read -r verdict var detail; do
  [ -n "$verdict" ] || continue
  case "$verdict" in
    OK) echo "  ok: $var — $detail" ;;
    *)  echo "  FAIL: $var — $detail"; fail=1 ;;
  esac
done <<< "$pins"

echo "--- $([ "$fail" -eq 0 ] && echo 'options, pins and versions agree with the pinned build' || echo 'SEE FAILURES ABOVE')"
exit "$fail"
