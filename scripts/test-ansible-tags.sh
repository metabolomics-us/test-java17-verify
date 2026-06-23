#!/usr/bin/env bash
# test-ansible-tags.sh — assert site.yml exposes the phase tags the tutorial uses.
set -uo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)/ansible"
out="$(cd "$DIR" && ansible-playbook site.yml --list-tags 2>/dev/null)" || { echo "FAIL: list-tags errored"; exit 1; }
fail=0
for tag in common head storage monitoring; do
  if echo "$out" | grep -qE "\b${tag}\b"; then echo "  ok: tag '$tag' present"
  else echo "  FAIL: tag '$tag' missing"; fail=1; fi
done
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
