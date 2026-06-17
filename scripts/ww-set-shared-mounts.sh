#!/usr/bin/env bash
#
# ww-set-shared-mounts.sh — point the Warewulf default profile's fstab resources at the
# BeeGFS shared trees (replacing the stock NFS warewulf:/home + warewulf:/opt entries).
# Runs on the head as root. Idempotent: re-running sets the same three entries.
#
# The fstab overlay renders these into each node's /etc/fstab; systemd-fstab-generator
# turns _netdev,x-systemd.automount into cycle-free remote-fs automount units. See spec
# docs/superpowers/specs/2026-06-17-shared-mount-reconciliation-design.md.
#
# Usage (on the head):  ./scripts/ww-set-shared-mounts.sh
# Env: NODESCONF=/etc/warewulf/nodes.conf  PROFILE=default  DRY_RUN=1 (print, don't write)
set -euo pipefail

NODESCONF="${NODESCONF:-/etc/warewulf/nodes.conf}"
PROFILE="${PROFILE:-default}"
MNTOPS="bind,nofail,_netdev,x-systemd.automount,x-systemd.requires=beegfs-client.service"
# spec|file pairs for the three BeeGFS binds (sub-tree under /mnt/beegfs -> mountpoint):
BINDS="/mnt/beegfs/home|/home /mnt/beegfs/scratch|/scratch /mnt/beegfs/opt-ohpc-pub|/opt/ohpc/pub"

if [ "${DRY_RUN:-0}" = "1" ]; then
  echo "would set ${PROFILE} profile resources.fstab in ${NODESCONF} to:"
  for b in $BINDS; do
    echo "  spec=${b%%|*} file=${b##*|} vfstype=none mntops=${MNTOPS}"
  done
  echo "would run: wwctl overlay build"
  exit 0
fi

python3 - "$NODESCONF" "$PROFILE" "$MNTOPS" "$BINDS" <<'PY'
import os, sys, tempfile, yaml
path, profile, mntops, binds = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(path) as f:
    doc = yaml.safe_load(f)
if not isinstance(doc, dict) or "nodeprofiles" not in doc:
    sys.exit(f"error: {path} has no 'nodeprofiles' key — is this a Warewulf nodes.conf?")
if profile not in doc["nodeprofiles"]:
    sys.exit(f"error: profile '{profile}' not in {path}; available: {list(doc['nodeprofiles'])}")
prof = doc["nodeprofiles"][profile]
res = prof.setdefault("resources", {})
res["fstab"] = [
    {"spec": b.split("|", 1)[0], "file": b.split("|", 1)[1], "vfstype": "none", "mntops": mntops}
    for b in binds.split()
]
# Atomic rewrite: dump to a temp file in the same dir, then os.replace — so a crash
# mid-dump never truncates the live Warewulf node/profile database.
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".", suffix=".tmp")
try:
    with os.fdopen(fd, "w") as f:
        yaml.safe_dump(doc, f, default_flow_style=False, sort_keys=False)
    os.replace(tmp, path)
except BaseException:
    os.unlink(tmp)
    raise
print(f"set {profile} resources.fstab to {len(res['fstab'])} BeeGFS bind entries")
PY

wwctl overlay build
echo "done. nodes pick up the new fstab on next overlay fetch / reboot." >&2
