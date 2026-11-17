#!/usr/bin/env bash
# capture-woodpecker-options.sh — write the option fixture that
# scripts/test-woodpecker-env-options.sh checks the role's env templates against.
#
# WHY THIS EXISTS. Ansible writes /etc/woodpecker/server.env from
# templates/server.env.j2 and the agent env from templates/local-agent.env.j2.
# Woodpecker reads those names once at start-up; a name the build does not define
# is not an error, it is an ignored line -- so an option renamed or dropped
# upstream keeps looking configured while it silently does nothing. That is the
# same failure as WOODPECKER_FORWARD_AUTH on a stock build
# (docs/runbooks/woodpecker-forward-auth.md), one level further down. The fixture
# makes "the pinned version accepts what we write" a gate instead of a hope.
#
# WHAT IT CAPTURES, from the real upstream source at one tag:
#   server_flags  -- option names cmd/server/flags.go defines (flag Name plus any
#                    cli.EnvVars alias it lists), converted to WOODPECKER_<NAME>
#   agent_flags   -- the same from cmd/agent/core/flags.go
#   other_env     -- every WOODPECKER_* string that appears in Go source outside
#                    the agent binary, cmd/cli, tests and docs: the settings-style
#                    reads (database, forge, host, log store, trusted clone ...)
#                    that are not urfave flags.
# The three lists stay separate so the test can say HOW a name was matched: a
# name satisfied only by `other_env` deserves a look, a name found nowhere is a bug.
#
# Needs network (it clones upstream); it is a maintenance tool, not part of the
# CI gate -- the gate reads the committed fixture.
#
# usage: capture-woodpecker-options.sh <tag> [out-file]
#        capture-woodpecker-options.sh v3.20.1 scripts/fixtures/woodpecker-options-3.20.1.json
set -uo pipefail
TAG="${1:?usage: capture-woodpecker-options.sh <tag> [out-file]}"
OUT="${2:-}"
UPSTREAM="${WOODPECKER_UPSTREAM:-https://github.com/woodpecker-ci/woodpecker}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "cloning $UPSTREAM @ $TAG (shallow) ..." >&2
git clone -q --depth 1 --branch "$TAG" "$UPSTREAM" "$WORK/woodpecker" || {
  echo "FAIL: could not clone $UPSTREAM at $TAG" >&2; exit 1; }
SRC="$WORK/woodpecker"
[ -f "$SRC/cmd/server/flags.go" ] || { echo "FAIL: $TAG has no cmd/server/flags.go" >&2; exit 1; }

python3 - "$SRC" "$TAG" "${OUT:-/dev/stdout}" "$UPSTREAM" <<'PY'
import json, re, sys, pathlib

src, tag, out, upstream = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
src = pathlib.Path(src)

def envify(name):
    return "WOODPECKER_" + name.replace("-", "_").upper()

def flags_file(rel):
    """Option env names one binary defines: --foo is read from WOODPECKER_FOO, and
    a flag may list extra accepted names with cli.EnvVars("A", "B")."""
    p = src / rel
    if not p.is_file():
        return []
    text = p.read_text()
    names = {envify(n) for n in re.findall(r'Name:\s+"([a-z0-9-]+)"', text)}
    names |= set(re.findall(r'\b(WOODPECKER_[A-Z0-9_]+)', text))
    return sorted(names)

# Settings-style reads: env names the code looks up without a flag definition.
# Excluded on purpose: the agent binary (its own list), the CLI (different
# program, e.g. WOODPECKER_TOKEN for `wp --token`), tests, docs, and the
# autoscaler (its own container, not something this role runs).
skip = re.compile(r'(^|/)(docs|cmd/cli|cmd/agent|shared/autoscaler)/|_test\.go$|\.md$')
other = set()
for p in src.rglob("*.go"):
    rel = str(p.relative_to(src))
    if skip.search(rel):
        continue
    other |= set(re.findall(r'\bWOODPECKER_[A-Z0-9_]+', p.read_text()))

doc = {
    "source": "woodpecker-ci/woodpecker",
    "tag": tag,
    "captured_by": "scripts/capture-woodpecker-options.sh",
    "captured_from": f"{upstream} @ {tag}".replace("https://", ""),
    "counts": {},
    "server_flags": flags_file("cmd/server/flags.go"),
    "agent_flags": flags_file("cmd/agent/core/flags.go"),
    "other_env": sorted(other),
}
doc["counts"] = {k: len(v) for k, v in doc.items() if isinstance(v, list)}
text = json.dumps(doc, indent=2, sort_keys=True) + "\n"
if out == "/dev/stdout":
    sys.stdout.write(text)
else:
    pathlib.Path(out).write_text(text)
    print(f"wrote {out}: {doc['counts']}", file=sys.stderr)
PY
