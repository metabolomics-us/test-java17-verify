#!/usr/bin/env bash
# handoff.sh — Phase 0b: make the freshly-installed head the Ansible control node.
# Run from the WORKSTATION; targets the head over SSH.
#
#   ./bootstrap/handoff.sh                          # rsync THIS checkout to the head (default)
#   SRC_MODE=git REPO=<url> ./bootstrap/handoff.sh  # git-clone instead (public repos only)
#
# Defaults to the FABRIC IP (192.168.5.31): the workstation sits on the .5 fabric but usually has
# no route to the head's campus address. The repo is PRIVATE and the head has no GitHub creds, so
# the default delivery is an rsync of this local checkout (a clone would fail to authenticate).
# Also: gives the head's root a self-SSH key (Ansible targets the head at its own IP over SSH, so
# the head must be able to SSH to itself) and stages the vault password file if present locally.
# Env: HEAD=root@192.168.5.31  DEST=/root/cluster  SRC_MODE=rsync|git  BRANCH=main
#      VAULT_PASS_FILE=~/.fiehnlab-vault-pass  DRY_RUN=1
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_LOCAL="$(cd "$HERE/.." && pwd)"
HEAD="${HEAD:-root@192.168.5.31}"
DEST="${DEST:-/root/cluster}"
SRC_MODE="${SRC_MODE:-rsync}"
BRANCH="${BRANCH:-main}"
VAULT_PASS_FILE="${VAULT_PASS_FILE:-$HOME/.fiehnlab-vault-pass}"
run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "+ $*"; else "$@"; fi; }
# run_capture is like run but returns stdout; under DRY_RUN it yields nothing, since there is no
# command to execute.
run_capture(){ if [ "${DRY_RUN:-0}" = "1" ]; then return 0; else "$@"; fi; }
hssh(){ run ssh -o StrictHostKeyChecking=accept-new "$HEAD" "$@"; }

# 1. Toolchain on the head
hssh "dnf install -y ansible-core git rsync"

# 2. Deliver the repo
case "$SRC_MODE" in
  rsync)
    echo "Delivering repo via rsync: $REPO_LOCAL/ -> $HEAD:$DEST/ (private-repo safe)" >&2
    run rsync -aH --chown=root:root --delete -e ssh --exclude='.dev.pid' "$REPO_LOCAL/" "$HEAD:$DEST/"
    ;;
  git)
    : "${REPO:?SRC_MODE=git needs REPO=<git url>}"
    hssh "test -d '$DEST/.git' || git clone --branch '$BRANCH' '$REPO' '$DEST'"
    hssh "cd '$DEST' && git fetch origin && git checkout '$BRANCH' && git pull --ff-only"
    ;;
  *) echo "FATAL: SRC_MODE must be 'rsync' or 'git'" >&2; exit 1 ;;
esac

# 2b. Record WHICH COMMIT was delivered, on the head, where it can be read back.
#
# rsync is the default mode precisely because the repo is private and the head has no GitHub
# credentials -- and it leaves the tree with no revision of its own. `git rev-parse HEAD` fails under
# /root/cluster, so nothing on the head can say what it is running. The playbooks that take
# cluster_repo_dir (drift-check, health-check, reprovision) then act on a tree whose age nobody can
# state: drift-check's dry-run converge reports "drift" for a checkout that is merely old, and a real
# converge from it silently deletes vhosts the tree predates (issue #217 -- the purge now refuses, but
# the tree still cannot say what it is). Stamp the source commit so `which commit is this node
# converging from?` has an answer offline.
if [ "$SRC_MODE" = git ]; then
  SRC_REV="$(run_capture ssh "$HEAD" "git -C '$DEST' rev-parse HEAD 2>/dev/null")" || SRC_REV=""
else
  SRC_REV="$(git -C "$REPO_LOCAL" rev-parse HEAD 2>/dev/null || true)"
fi
SRC_BRANCH="$(git -C "$REPO_LOCAL" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
STAMP="commit=${SRC_REV:-unknown}
branch=${SRC_BRANCH:-unknown}
mode=$SRC_MODE
delivered=$(date -u +%Y-%m-%dT%H:%M:%SZ)
source=$(hostname)"
echo "Recording delivered revision -> $HEAD:$DEST/.cluster-rev (${SRC_REV:-unknown}, mode=$SRC_MODE)" >&2
if [ "${DRY_RUN:-0}" = "1" ]; then
  echo "+ ssh $HEAD 'cat > $DEST/.cluster-rev' <<EOF" >&2
  echo "$STAMP" >&2
  echo "+ EOF" >&2
else
  printf '%s\n' "$STAMP" | ssh "$HEAD" "cat > '$DEST/.cluster-rev'; chmod 644 '$DEST/.cluster-rev'"
fi

# 3. Head self-SSH: the inventory targets the head at its own IP over SSH, so root must be able to
#    SSH to itself (the kickstart only authorizes the workstation key, not a head-local key).
hssh "test -f /root/.ssh/id_ed25519 || ssh-keygen -t ed25519 -N '' -C head-self -f /root/.ssh/id_ed25519"
hssh "grep -qf /root/.ssh/id_ed25519.pub /root/.ssh/authorized_keys 2>/dev/null || cat /root/.ssh/id_ed25519.pub >> /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys"

# 4. Stage the vault password file if the operator has one locally (Phase 1 needs it; never committed).
if [ -f "$VAULT_PASS_FILE" ]; then
  echo "Staging vault password file -> $HEAD:/root/.fiehnlab-vault-pass" >&2
  run scp -q "$VAULT_PASS_FILE" "$HEAD:/root/.fiehnlab-vault-pass"
  hssh "chmod 600 /root/.fiehnlab-vault-pass"
else
  echo "NOTE: $VAULT_PASS_FILE not found locally — stage /root/.fiehnlab-vault-pass on the head before site.yml." >&2
fi

# 5. Collections + preflight syntax check
# retry: galaxy.ansible.com downloads occasionally hit a transient DNS/uplink blip on the head.
hssh "cd '$DEST/ansible' && for t in 1 2 3 4 5; do ansible-galaxy install -r requirements.yml && break || { echo \"galaxy retry \$t\"; sleep 5; }; done"
hssh "cd '$DEST/ansible' && ansible-playbook playbooks/bootstrap-head.yml --syntax-check"
echo "Control node is now the head ($HEAD), repo at $DEST (mode=$SRC_MODE). Next: run site.yml (tutorial 03)." >&2
