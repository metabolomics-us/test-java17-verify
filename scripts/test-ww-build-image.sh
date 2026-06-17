#!/usr/bin/env bash
#
# test-ww-build-image.sh — offline tests for ww-build-image.sh (DRY_RUN).
# Locks the WW 4.7 build sequence: import -> dnf --installroot -> configs ->
# chroot post-install -> syncuser -> build. The image must be populated via
# dnf --installroot (NOT wwctl exec, which runs with --build and masks the
# inner command's exit code, so a failed dnf install looks successful).
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

DRY_RUN=1 HEAD_IP=192.168.5.31 DNS="1.2.3.4" "$DIR/ww-build-image.sh" > "$TMP/out.txt" 2>&1 \
  || { echo "FAIL: exited non-zero"; cat "$TMP/out.txt"; exit 1; }
OUT="$TMP/out.txt"

check "imports rocky9 base image"            'wwctl image import .*rockylinux:9 rocky9' "$OUT"
check "installs into rootfs via installroot" 'dnf --installroot=[^ ]*rocky9/rootfs .* install' "$OUT"
check "points dnf at the head's reposdir"    'dnf --installroot=[^ ]*rocky9/rootfs .*--setopt=reposdir=/etc/yum.repos.d' "$OUT"
check "installs the slurmd daemon"           'slurm-slurmd-ohpc' "$OUT"
check "installs apptainer"                   'apptainer' "$OUT"
check "installs beegfs client"               'beegfs-client' "$OUT"
check "installs ignition (disk provisioning)" 'dnf --installroot=[^ ]*rocky9/rootfs .* ignition' "$OUT"
check "post-install runs inside chroot"      'chroot [^ ]*rocky9/rootfs' "$OUT"
check "creates bind + localscratch target dirs" 'mkdir -p /home /scratch /opt/ohpc/pub /localscratch /localscratch2' "$OUT"
check "scratch automount unit written"       'WRITE [^:]*/etc/systemd/system/scratch\.automount:' "$OUT"
check "home automount unit written"          'WRITE [^:]*/etc/systemd/system/home\.automount:' "$OUT"
check "opt-ohpc-pub automount unit written"  'WRITE [^:]*/etc/systemd/system/opt-ohpc-pub\.automount:' "$OUT"
check "scratch bind .mount unit written"     'WRITE [^:]*/etc/systemd/system/scratch\.mount: \[Unit\]' "$OUT"
check "home bind .mount unit written"        'WRITE [^:]*/etc/systemd/system/home\.mount: \[Unit\]' "$OUT"
check "opt-ohpc-pub bind .mount unit written" 'WRITE [^:]*/etc/systemd/system/opt-ohpc-pub\.mount: \[Unit\]' "$OUT"
check "bind mount requires beegfs client"    '^Requires=beegfs-client\.service' "$OUT"
check "automount section declared"           '^\[Automount\]' "$OUT"
check "enables automount units"              'systemctl enable .*home\.automount scratch\.automount opt-ohpc-pub\.automount' "$OUT"
check_not "does not enable raw bind .mount units" 'systemctl enable [^;]*scratch\.mount' "$OUT"
check "configless slurmd points at head"     'conf-server 192\.168\.5\.31' "$OUT"
check "chrony points at head"                'server 192\.168\.5\.31 iburst' "$OUT"
check "beegfs kernel module built for image kernel" 'KDIR=/usr/src/kernels' "$OUT"
check "users synced into image"              'wwctl image syncuser --write rocky9' "$OUT"
check "image built last"                     'wwctl image build rocky9' "$OUT"
# regressions we must never reintroduce:
check_not "no submission-only slurm client pkg" 'ohpc-slurm-client' "$OUT"
check_not "image not populated via wwctl exec"  'wwctl (container|image) exec' "$OUT"
# build must come after syncuser
[ "$(grep -n 'syncuser' "$OUT" | head -1 | cut -d: -f1)" -lt \
  "$(grep -n 'image build rocky9' "$OUT" | head -1 | cut -d: -f1)" ] \
  && echo "  ok: syncuser precedes build" || { echo "  FAIL: build before syncuser"; fail=1; }

# HEAD_IP is mandatory
if DRY_RUN=1 DNS=1.2.3.4 HEAD_IP= "$DIR/ww-build-image.sh" >/dev/null 2>&1; then
  echo "  FAIL: missing HEAD_IP did not error"; fail=1
else echo "  ok: missing HEAD_IP errors out"; fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
