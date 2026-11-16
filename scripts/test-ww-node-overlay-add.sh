#!/usr/bin/env bash
#
# test-ww-node-overlay-add.sh — tests for ww-node-overlay-add.sh against a REAL Warewulf
# 4.7.0 nodes.conf excerpt (scripts/fixtures/ww47-nodes-kvm-node-7.conf, captured from the
# head). No wwctl stub: DRY_RUN=1 prints the exact command the script would run, and the
# test applies that list to a copy of the fixture to emulate `wwctl node set` (REPLACE
# semantics, as measured on 4.7.0) so back-to-back role runs are exercised in both orders.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
FIX="$DIR/fixtures/ww47-nodes-kvm-node-7.conf"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
eq(){ if [ "$2" = "$3" ]; then echo "  ok: $1"; else echo "  FAIL: $1 — want '$2' got '$3'"; fail=1; fi; }

# run the helper as a role would; echo its stdout. $1=conf $2=node $3=overlay
add(){ NODESCONF="$1" DRY_RUN=1 "$DIR/ww-node-overlay-add.sh" "$2" "$3" 2>&1; }
# emulate the REPLACE of `wwctl node set --system-overlays=LIST NODE` on a conf copy.
apply(){ python3 - "$1" "$2" "$3" <<'PY'
import sys, yaml
p, node, lst = sys.argv[1:4]
d = yaml.safe_load(open(p))
d["nodes"][node]["system overlay"] = lst.split(",")
yaml.safe_dump(d, open(p, "w"), sort_keys=False)
PY
}
# the node-level list currently in conf, comma-joined
nodelevel(){ python3 -c 'import sys,yaml;print(",".join(yaml.safe_load(open(sys.argv[1]))["nodes"][sys.argv[2]].get("system overlay") or []))' "$1" "$2"; }
# run one role: add, and if it wants to set, apply. echoes the first output line's verdict
role(){ local out; out="$(add "$1" "$2" "$3")"
  local l; l="$(printf '%s\n' "$out" | sed -n 's/.*--system-overlays=\([^ ]*\) .*/\1/p')"
  [ -n "$l" ] && apply "$1" "$2" "$l"; printf '%s\n' "$out" | tail -1; }

echo "--- real state: denoise-only node gets flasheic ADDED, denoise kept"
out="$(add "$FIX" kvm-node-7 flasheic-service)"
eq "sets union, existing first, new last" \
  "would run: wwctl node set --yes --system-overlays=denoise-service,flasheic-service kvm-node-7" "$(printf '%s\n' "$out" | head -1)"
eq "reports a change" OVERLAY_SET_NOW "$(printf '%s\n' "$out" | tail -1)"
case "$out" in *wwinit*|*site*) echo "  FAIL: profile overlays leaked into the node-level list"; fail=1;; *) echo "  ok: profile overlays not copied into node-level";; esac

echo "--- idempotent: overlay already node-level => no change, no command"
out="$(add "$FIX" kvm-node-7 denoise-service)"
eq "NOTHING_TO_DO" NOTHING_TO_DO "$out"

echo "--- empty node-level list (node with no overlays)"
eq "only the new overlay" "would run: wwctl node set --yes --system-overlays=flasheic-service kvm-node-9" \
  "$(add "$FIX" kvm-node-9 flasheic-service | head -1)"

echo "--- order A: flasheic then denoise"
cp "$FIX" "$TMP/a.conf"   # start empty: both roles run from scratch
python3 - "$TMP/a.conf" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1])); d["nodes"]["kvm-node-7"]["system overlay"] = []
yaml.safe_dump(d, open(sys.argv[1], "w"), sort_keys=False)
PY
role "$TMP/a.conf" kvm-node-7 flasheic-service >/dev/null
role "$TMP/a.conf" kvm-node-7 denoise-service >/dev/null
eq "both survive" "flasheic-service,denoise-service" "$(nodelevel "$TMP/a.conf" kvm-node-7)"
eq "re-run flasheic is a no-op" NOTHING_TO_DO "$(role "$TMP/a.conf" kvm-node-7 flasheic-service)"
eq "re-run denoise is a no-op" NOTHING_TO_DO "$(role "$TMP/a.conf" kvm-node-7 denoise-service)"

echo "--- order B: denoise then flasheic (the real incident, replayed)"
cp "$FIX" "$TMP/b.conf"   # denoise already there, as on the head
role "$TMP/b.conf" kvm-node-7 flasheic-service >/dev/null
role "$TMP/b.conf" kvm-node-7 denoise-service >/dev/null
eq "both survive" "denoise-service,flasheic-service" "$(nodelevel "$TMP/b.conf" kvm-node-7)"

echo "--- errors"
out="$(add "$FIX" no-such-node x)"
case "$out" in *"not in"*) echo "  ok: unknown node is an error";; *) echo "  FAIL: unknown node not rejected: $out"; fail=1;; esac

echo "--- roles call the helper and no longer call wwctl node set"
for r in flasheic denoise; do
  f="$DIR/../ansible/roles/${r}_nodes/tasks/main.yml"
  if grep -q 'ww-node-overlay-add.sh' "$f"; then echo "  ok: $r uses helper"; else echo "  FAIL: $r does not use helper"; fail=1; fi
  if grep -q 'wwctl node set --yes' "$f"; then echo "  FAIL: $r still calls wwctl node set directly"; fail=1; else echo "  ok: $r has no direct node set"; fi
done

# Malformed entries fail loudly instead of guessing (review of #241).
printf 'nodes:\n  n1:\n    system overlay: foo\n  n2:\n' > "$TMP/odd.conf"
add "$TMP/odd.conf" n1 bar >/dev/null; eq "scalar system overlay is refused" 1 "$?"
eq "node with no keys gets just the overlay" "would run: wwctl node set --yes --system-overlays=bar n2" "$(add "$TMP/odd.conf" n2 bar | head -1)"
add "$TMP/odd.conf" n2 a,b >/dev/null; eq "overlay name with a comma is refused" 2 "$?"

if [ "$fail" -eq 0 ]; then echo "PASS"; else echo "FAILED"; exit 1; fi
