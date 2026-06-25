#!/usr/bin/env bash
# add-user.sh — add a cluster user: append to group_vars/all/users.yml, then apply `--tags users`
# (live to compute via the users overlay; ~60s, no reboot). Run on the head.
#   bin/add-user.sh NAME UID PUBKEY [COMMENT]
#   bin/add-user.sh --edit-only NAME UID PUBKEY [COMMENT]   # edit the list only (no ansible)
set -euo pipefail
EDIT_ONLY=0; [ "${1:-}" = "--edit-only" ] && { EDIT_ONLY=1; shift; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
USERS_FILE="${USERS_FILE:-$ROOT/ansible/group_vars/all/users.yml}"

NAME="${1:?usage: add-user.sh NAME UID PUBKEY [COMMENT]}"
UID_="${2:?need uid (>=1000, unique, stable)}"
PUBKEY="${3:?need ssh pubkey}"
COMMENT="${4:-}"
COMMENT="${COMMENT//\"/}"   # strip " — would break YAML inline value

[[ "$NAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "bad user name: $NAME" >&2; exit 1; }
[[ "$UID_" =~ ^[0-9]+$ ]] && [ "$UID_" -ge 1000 ] || { echo "uid must be an integer >=1000" >&2; exit 1; }
grep -qE "name:[[:space:]]*$NAME([[:space:],}]|$)" "$USERS_FILE" && { echo "user '$NAME' already present" >&2; exit 1; }
grep -qE "uid:[[:space:]]*$UID_([[:space:],}]|$)" "$USERS_FILE" && { echo "uid $UID_ already in use" >&2; exit 1; }

# Collapse `cluster_users: []` to a block list on first add.
sed -i -E 's/^cluster_users:[[:space:]]*\[\][[:space:]]*$/cluster_users:/' "$USERS_FILE"
printf '  - { name: %s, uid: %s, comment: "%s", pubkeys: ["%s"] }\n' "$NAME" "$UID_" "$COMMENT" "$PUBKEY" >> "$USERS_FILE"
echo "added $NAME (uid $UID_) to $USERS_FILE"

[ "$EDIT_ONLY" = 1 ] && exit 0
cd "$ROOT/ansible"
ansible-playbook site.yml --tags users
echo "applied. user is live on the head now and on compute within ~60s. Commit: git add $USERS_FILE && git commit -m 'users: add $NAME'"
