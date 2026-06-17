#!/usr/bin/env bash
#
# test-ww-set-shared-mounts.sh — offline tests for ww-set-shared-mounts.sh.
# Covers: DRY_RUN prints the intended BeeGFS bind resources (and no NFS); a real
# run rewrites a fixture nodes.conf, replacing the stock NFS fstab resources with
# three _netdev automount bind entries. wwctl is stubbed via a PATH shim.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

# --- DRY_RUN: prints intent, touches nothing ---
DRY_RUN=1 "$DIR/ww-set-shared-mounts.sh" > "$TMP/dry.txt" 2>&1 || { echo "FAIL: dry-run exited non-zero"; cat "$TMP/dry.txt"; exit 1; }
DRY="$TMP/dry.txt"
check "dry-run sets /home bind"        'spec=/mnt/beegfs/home file=/home vfstype=none' "$DRY"
check "dry-run sets /scratch bind"     'spec=/mnt/beegfs/scratch file=/scratch vfstype=none' "$DRY"
check "dry-run sets /opt/ohpc/pub bind" 'spec=/mnt/beegfs/opt-ohpc-pub file=/opt/ohpc/pub vfstype=none' "$DRY"
check "dry-run uses _netdev automount beegfs mntops" 'bind,nofail,_netdev,x-systemd\.automount,x-systemd\.requires=beegfs-client\.service' "$DRY"
check "dry-run rebuilds overlay"       'wwctl overlay build' "$DRY"
check_not "dry-run leaves no NFS entry" 'vfstype=nfs|warewulf:' "$DRY"

# --- real run against a fixture nodes.conf, with wwctl stubbed ---
cat > "$TMP/nodes.conf" <<'EOF'
nodeprofiles:
  default:
    comment: This profile is automatically included for each node
    image name: rocky9
    resources:
      fstab:
        - file: /home
          mntops: defaults,nofail
          spec: warewulf:/home
          vfstype: nfs
        - file: /opt
          mntops: defaults,noauto,nofail,ro
          spec: warewulf:/opt
          vfstype: nfs
nodes: {}
EOF
mkdir -p "$TMP/bin"; printf '#!/bin/sh\necho "stub wwctl $*"\n' > "$TMP/bin/wwctl"; chmod +x "$TMP/bin/wwctl"

PATH="$TMP/bin:$PATH" NODESCONF="$TMP/nodes.conf" "$DIR/ww-set-shared-mounts.sh" > "$TMP/real.txt" 2>&1 \
  || { echo "FAIL: real run exited non-zero"; cat "$TMP/real.txt"; exit 1; }

check "real run reports 3 bind entries set" 'resources.fstab to 3 BeeGFS bind entries' "$TMP/real.txt"
# verify the rewritten fixture with python (asserts structure, not just text)
python3 - "$TMP/nodes.conf" <<'PY' && echo "  ok: fixture rewritten correctly" || { echo "  FAIL: fixture rewrite wrong"; fail=1; }
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
fstab = doc["nodeprofiles"]["default"]["resources"]["fstab"]
specs = {e["spec"]: e for e in fstab}
assert set(specs) == {"/mnt/beegfs/home","/mnt/beegfs/scratch","/mnt/beegfs/opt-ohpc-pub"}, specs
files = {e["spec"]: e["file"] for e in fstab}
assert files["/mnt/beegfs/opt-ohpc-pub"] == "/opt/ohpc/pub", files
for e in fstab:
    assert e["vfstype"] == "none", e
    assert e["mntops"] == "bind,nofail,_netdev,x-systemd.automount,x-systemd.requires=beegfs-client.service", e
assert not any(e.get("vfstype") == "nfs" for e in fstab)
PY

# --- idempotency: a second run must still yield exactly 3 entries (replace, not append) ---
PATH="$TMP/bin:$PATH" NODESCONF="$TMP/nodes.conf" "$DIR/ww-set-shared-mounts.sh" > "$TMP/real2.txt" 2>&1 \
  || { echo "FAIL: second run exited non-zero"; cat "$TMP/real2.txt"; exit 1; }
check "second run still reports 3 entries (idempotent)" 'resources.fstab to 3 BeeGFS bind entries' "$TMP/real2.txt"
python3 - "$TMP/nodes.conf" <<'PY' && echo "  ok: idempotent — still exactly 3 entries" || { echo "  FAIL: not idempotent"; fail=1; }
import sys, yaml
fstab = yaml.safe_load(open(sys.argv[1]))["nodeprofiles"]["default"]["resources"]["fstab"]
assert len(fstab) == 3, f"expected 3 entries after second run, got {len(fstab)}"
PY

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
