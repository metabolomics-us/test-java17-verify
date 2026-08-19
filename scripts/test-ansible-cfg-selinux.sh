#!/usr/bin/env bash
#
# test-ansible-cfg-selinux.sh — locks the fix for Ansible crashing when writing
# files onto BeeGFS-mounted paths (e.g. /opt/ohpc/pub, roles/head/tasks/slurm.yml's
# local slurm modulefile). BeeGFS is a real kernel filesystem (not FUSE), so it's
# not in ansible-core's default special_context_filesystems list; on a head with
# SELinux permissive (not disabled), Ansible still tries to set a file context and
# fails with "invalid selinux context: [Errno 95] Operation not supported".
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CFG="$ROOT/ansible/ansible.cfg"

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

[ -f "$CFG" ] || { echo "FAIL: $CFG missing"; exit 1; }
check "has a [selinux] section" '^\[selinux\]' "$CFG"
check "adds beegfs to special_context_filesystems (keeps ansible-core defaults)" \
  '^special_context_filesystems\s*=.*\bfuse\b.*\bnfs\b.*\bbeegfs\b' "$CFG"

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
