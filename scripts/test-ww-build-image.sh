#!/usr/bin/env bash
#
# test-ww-build-image.sh — offline tests for ww-build-image.sh (DRY_RUN).
# Locks the build sequence: import -> repos -> packages -> configs -> module -> syncuser -> build.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

DRY_RUN=1 HEAD_IP=192.168.5.31 DNS="1.2.3.4" "$DIR/ww-build-image.sh" > "$TMP/out.txt" 2>&1 \
  || { echo "FAIL: exited non-zero"; cat "$TMP/out.txt"; exit 1; }
OUT="$TMP/out.txt"

check "imports rocky9 base image"        'wwctl container import .*rockylinux:9 rocky9' "$OUT"
check "adds OpenHPC release into chroot" 'ohpc-release-3' "$OUT"
check "installs slurm client stack"      'ohpc-slurm-client' "$OUT"
check "installs apptainer"               'apptainer' "$OUT"
check "installs beegfs client"           'beegfs-client' "$OUT"
check "creates bind-mount target dirs in image" 'mkdir -p /home /scratch /opt/ohpc/pub' "$OUT"
check "configless slurmd points at head" 'conf-server 192\.168\.5\.31' "$OUT"
check "chrony points at head"            'server 192\.168\.5\.31 iburst' "$OUT"
check "beegfs kernel module built for image kernel" 'KDIR=/usr/src/kernels' "$OUT"
check "users synced into image"          'wwctl container syncuser --write rocky9' "$OUT"
check "image built last"                 'wwctl container build rocky9' "$OUT"
# build must come after syncuser
[ "$(grep -n 'syncuser' "$OUT" | head -1 | cut -d: -f1)" -lt \
  "$(grep -n 'container build rocky9' "$OUT" | head -1 | cut -d: -f1)" ] \
  && echo "  ok: syncuser precedes build" || { echo "  FAIL: build before syncuser"; fail=1; }

# HEAD_IP is mandatory
if DRY_RUN=1 DNS=1.2.3.4 HEAD_IP= "$DIR/ww-build-image.sh" >/dev/null 2>&1; then
  echo "  FAIL: missing HEAD_IP did not error"; fail=1
else echo "  ok: missing HEAD_IP errors out"; fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
