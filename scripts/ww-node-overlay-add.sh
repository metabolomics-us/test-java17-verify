#!/usr/bin/env bash
#
# ww-node-overlay-add.sh NODE OVERLAY — add a system overlay to ONE node's node-level
# list without dropping what other roles already put there. Runs on the head as root.
#
# WHY this exists: on Warewulf 4.7.0 `wwctl node set --system-overlays=X` REPLACES the
# node-level list (measured on the head: flasheic_nodes set flasheic-service, then
# denoise_nodes set denoise-service and flasheic-service vanished, so a rebooted
# kvm-node-7 came up without flasheic.service). It does NOT add, and passing a list
# never "duplicates" the profile's overlays either — profile overlays live in the
# profile, not in the node-level list. So we always set (current node-level) U {NEW}.
#
# WHY nodes.conf and not `wwctl node list -a`: that output (also -j/-y/export) is the
# MERGED view (profile list + node list, flattened), so feeding it back into
# `node set` would copy every profile overlay into the node and freeze them there.
# The `system overlay:` key under nodes.<NODE> in nodes.conf is exactly the node-level
# list. Only that key is read; nothing else in the file is touched or printed.
#
# Prints NOTHING_TO_DO (already present) or OVERLAY_SET_NOW (set, or would set under
# DRY_RUN=1) so Ansible can derive changed_when. Order is preserved, new overlay last.
#
# Usage (on the head):  ./scripts/ww-node-overlay-add.sh kvm-node-7 flasheic-service
# Env: NODESCONF=/etc/warewulf/nodes.conf  DRY_RUN=1 (print the wwctl command, don't run it)
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 NODE OVERLAY" >&2; exit 2; }
NODE="$1" OVERLAY="$2"
NODESCONF="${NODESCONF:-/etc/warewulf/nodes.conf}"
# wwctl splits --system-overlays on commas, so a comma would smuggle in a second overlay.
case "$OVERLAY" in *,*|"") echo "error: overlay name '$OVERLAY' is empty or has a comma" >&2; exit 2 ;; esac

LIST="$(python3 - "$NODESCONF" "$NODE" "$OVERLAY" <<'PY'
import sys, yaml
path, node, overlay = sys.argv[1:4]
with open(path) as f:
    doc = yaml.safe_load(f)
if not isinstance(doc, dict) or node not in (doc.get("nodes") or {}):
    sys.exit(f"error: node '{node}' not in {path}")
entry = doc["nodes"][node] or {}
cur = entry.get("system overlay") or []
# Warewulf writes a list; anything else would make `in` a substring test.
if not isinstance(cur, list) or not all(isinstance(x, str) for x in cur):
    sys.exit(f"error: node '{node}' system overlay in {path} is not a list of names")
print("PRESENT" if overlay in cur else ",".join(cur + [overlay]))
PY
)"

if [ "$LIST" = "PRESENT" ]; then
  echo NOTHING_TO_DO
elif [ "${DRY_RUN:-0}" = "1" ]; then
  echo "would run: wwctl node set --yes --system-overlays=$LIST $NODE"
  echo OVERLAY_SET_NOW
else
  wwctl node set --yes --system-overlays="$LIST" "$NODE"
  echo OVERLAY_SET_NOW
fi
