#!/usr/bin/env bash
# Offline tests for add/del-user list editing (USERS_FILE override, --edit-only: no ansible).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
UF="$tmp/users.yml"
printf -- '---\ncluster_users: []\n' > "$UF"
fail=0
check(){ if eval "$2"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }

USERS_FILE="$UF" "$ROOT/bin/add-user.sh" --edit-only alice 2002 "ssh-ed25519 AAA alice" "Alice"
check "alice appended"      "grep -q 'name: alice' '$UF'"
check "alice uid present"   "grep -q 'uid: 2002' '$UF'"
check "[] collapsed to list" "! grep -q 'cluster_users: \[\]' '$UF'"

# duplicate name refused (non-zero, no second line)
USERS_FILE="$UF" "$ROOT/bin/add-user.sh" --edit-only alice 2003 "ssh-ed25519 AAA alice2" "Dup"; rc=$?
check "dup name refused"    "[ $rc -ne 0 ]"
check "no dup line"         "[ $(grep -c 'name: alice' "$UF") -eq 1 ]"

# duplicate uid refused
USERS_FILE="$UF" "$ROOT/bin/add-user.sh" --edit-only bob 2002 "ssh-ed25519 AAA bob"; rc=$?
check "dup uid refused"     "[ $rc -ne 0 ]"

# add a second valid user, then delete the first
USERS_FILE="$UF" "$ROOT/bin/add-user.sh" --edit-only bob 2003 "ssh-ed25519 AAA bob"
check "bob appended"        "grep -q 'name: bob' '$UF'"
USERS_FILE="$UF" "$ROOT/bin/del-user.sh" --edit-only alice
check "alice removed"       "! grep -q 'name: alice' '$UF'"
check "bob remains"         "grep -q 'name: bob' '$UF'"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
