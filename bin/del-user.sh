#!/usr/bin/env bash
# del-user.sh — remove a cluster user from group_vars/all/users.yml, then re-apply `--tags users`
# (drops them from the compute overlay). The head account is left in place unless --purge. Run on head.
#   bin/del-user.sh NAME [--purge]
#   bin/del-user.sh --edit-only NAME      # edit the list only (no ansible)
set -euo pipefail
EDIT_ONLY=0; [ "${1:-}" = "--edit-only" ] && { EDIT_ONLY=1; shift; }
PURGE=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
USERS_FILE="${USERS_FILE:-$ROOT/ansible/group_vars/all/users.yml}"
NAME="${1:?usage: del-user.sh NAME [--purge]}"
[ "${2:-}" = "--purge" ] && PURGE=1

grep -qE "name:[[:space:]]*$NAME([[:space:],}]|$)" "$USERS_FILE" || { echo "user '$NAME' not in $USERS_FILE" >&2; exit 1; }
sed -i -E "/name:[[:space:]]*$NAME([[:space:],}]|$)/d" "$USERS_FILE"
echo "removed $NAME from $USERS_FILE"

[ "$EDIT_ONLY" = 1 ] && exit 0
cd "$ROOT/ansible"
ansible-playbook site.yml --tags users
if [ "$PURGE" = 1 ]; then
  echo "NOTE: --purge requested. Remove the head account + home manually if desired:"
  echo "  userdel -r $NAME   # deletes /home/$NAME on BeeGFS — irreversible"
fi
echo "applied. Commit: git add $USERS_FILE && git commit -m 'users: remove $NAME'"
