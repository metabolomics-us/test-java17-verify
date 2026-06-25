#!/usr/bin/env bash
# Unit tests for render-users-overlay.py (offline, stdlib only).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
R="$ROOT/scripts/render-users-overlay.py"
fail=0
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/base.passwd" <<EOF
root:x:0:0:root:/root:/bin/bash
daemon:x:2:2:daemon:/sbin:/sbin/nologin
nobody:x:65534:65534:Kernel Overflow User:/:/sbin/nologin
oldcompute:x:1001:1001:stale:/home/oldcompute:/bin/bash
EOF
cat > "$tmp/base.group" <<EOF
root:x:0:
daemon:x:2:
nobody:x:65534:
oldcompute:x:1001:
EOF

check(){ if eval "$2"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }

# Happy path: keep system accounts (<1000 or >=65000), drop stale uid-1000 base user,
# append cluster users.
echo '[{"name":"alice","uid":2002,"comment":"Alice","pubkeys":["ssh-ed25519 AAA alice"]}]' \
  | python3 "$R" --base-passwd "$tmp/base.passwd" --base-group "$tmp/base.group" --out-dir "$tmp/out"
P="$tmp/out/etc/passwd"; G="$tmp/out/etc/group"
check "root preserved"        "grep -q '^root:x:0:0:' '$P'"
check "daemon preserved"      "grep -q '^daemon:x:2:2:' '$P'"
check "nobody preserved"      "grep -q '^nobody:x:65534:' '$P'"
check "stale base user dropped" "! grep -q '^oldcompute:' '$P'"
check "alice present, uid 2002" "grep -q '^alice:x:2002:2002:Alice:/home/alice:/bin/bash$' '$P'"
check "alice group present"   "grep -q '^alice:x:2002:' '$G'"
check "no shadow written"     "! test -e '$tmp/out/etc/shadow'"

# Sanity guard: base with no root -> exit 2, write nothing.
printf 'daemon:x:2:2:daemon:/sbin:/sbin/nologin\n' > "$tmp/norootbase.passwd"
rm -rf "$tmp/out2"
echo '[]' | python3 "$R" --base-passwd "$tmp/norootbase.passwd" --base-group "$tmp/base.group" --out-dir "$tmp/out2"
rc=$?
check "no-root base refused (exit 2)" "[ $rc -eq 2 ]"
check "no-root base wrote nothing"    "! test -e '$tmp/out2/etc/passwd'"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
