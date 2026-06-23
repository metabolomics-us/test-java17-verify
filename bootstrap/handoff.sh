#!/usr/bin/env bash
# handoff.sh — Phase 0b: move the Ansible control node onto the head.
# Run from the WORKSTATION; targets the freshly-installed head over SSH.
#   HEAD=root@128.120.143.172 REPO=https://github.com/metabolomics-us/cluster.git ./bootstrap/handoff.sh
# Env: BRANCH=main  DEST=/root/cluster  DRY_RUN=1
set -euo pipefail
HEAD="${HEAD:-root@128.120.143.172}"
REPO="${REPO:?set REPO to this repos git URL}"
BRANCH="${BRANCH:-main}"
DEST="${DEST:-/root/cluster}"
run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "+ $*"; else "$@"; fi; }
hssh(){ run ssh -o StrictHostKeyChecking=accept-new "$HEAD" "$@"; }

hssh "dnf install -y ansible-core git"
hssh "test -d '$DEST/.git' || git clone --branch '$BRANCH' '$REPO' '$DEST'"
hssh "cd '$DEST' && git fetch origin && git checkout '$BRANCH' && git pull --ff-only"
hssh "cd '$DEST/ansible' && ansible-galaxy install -r requirements.yml"
hssh "cd '$DEST/ansible' && ansible-playbook playbooks/bootstrap-head.yml --syntax-check"
echo "Control node is now the head ($HEAD), repo at $DEST. Next: run site.yml (see tutorial 03)." >&2
