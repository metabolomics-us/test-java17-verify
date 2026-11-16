#!/usr/bin/env bash
# cluster-tree-provenance.sh -- answer "which commit is this tree, and how old is it?" for a tree that
# may have no git history at all.
#
# Why this exists: bootstrap/handoff.sh delivers the repo to the head with SRC_MODE=rsync by default,
# because the repo is private and the head has no GitHub credentials. An rsync-delivered tree carries
# no revision of its own -- `git rev-parse HEAD` under /root/cluster fails -- so every playbook that
# takes cluster_repo_dir (drift-check, health-check, reprovision) acts on a tree whose age nobody can
# state. What that costs in practice: drift-check's dry-run converge prints "drift" for a checkout that
# is merely old, and a real converge from it deletes live vhosts the tree predates (issue #217; the
# purge now refuses, but the tree still could not say what it was). handoff.sh writes .cluster-rev for
# exactly this question, and this script reads it back, preferring real git history when present.
#
#   scripts/cluster-tree-provenance.sh [DIR]        # DIR default: /root/cluster
#
# Output is key=value, one per line: commit branch mode delivered source age_days origin.
# origin is git (the tree has commits), stamp (only .cluster-rev) or none (provenance unknown).
# Always exits 0: this is a report. Callers print it; they do not gate on it.
set -uo pipefail

DIR="${1:-/root/cluster}"
now=$(date -u +%s)

commit="" branch="" mode="" delivered="" source="" origin="none"

if git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1 && \
   git -C "$DIR" rev-parse HEAD >/dev/null 2>&1; then
  origin="git"
  commit=$(git -C "$DIR" rev-parse HEAD)
  branch=$(git -C "$DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)
  epoch=$(git -C "$DIR" show -s --format=%ct HEAD 2>/dev/null || echo "")
  # The stamp still owns the delivery facts when it exists. A tree can have history purely because an
  # rsync handoff copied .git along -- measured on whiteale after a handoff, where `git rev-parse HEAD`
  # succeeds and would otherwise report mode=git for a tree that arrived by rsync. "Which commit" and
  # "how did it get here" are different questions; answer each from the source that actually knows.
  if [ -f "$DIR/.cluster-rev" ]; then
    mode=$(sed -n 's/^mode=//p' "$DIR/.cluster-rev" | head -1)
    delivered=$(sed -n 's/^delivered=//p' "$DIR/.cluster-rev" | head -1)
    source=$(sed -n 's/^source=//p' "$DIR/.cluster-rev" | head -1)
  fi
elif [ -f "$DIR/.cluster-rev" ]; then
  origin="stamp"
  commit=$(sed -n 's/^commit=//p' "$DIR/.cluster-rev" | head -1)
  branch=$(sed -n 's/^branch=//p' "$DIR/.cluster-rev" | head -1)
  mode=$(sed -n 's/^mode=//p' "$DIR/.cluster-rev" | head -1)
  delivered=$(sed -n 's/^delivered=//p' "$DIR/.cluster-rev" | head -1)
  source=$(sed -n 's/^source=//p' "$DIR/.cluster-rev" | head -1)
  epoch=""
  [ -n "$delivered" ] && epoch=$(date -u -d "$delivered" +%s 2>/dev/null || echo "")
fi

if [ "$origin" = none ]; then
  # A tree with neither commits nor a stamp: everything downstream that reports "drift" is reporting
  # against an unknown baseline. Say so in the same key=value stream so a caller cannot miss it.
  echo "commit=unknown"
  echo "branch=unknown"
  echo "mode=unknown"
  echo "delivered=unknown"
  echo "source=unknown"
  echo "age_days=unknown"
  echo "origin=none"
  echo "note=$DIR has no commits and no .cluster-rev; nothing here can say which commit it converges from"
  exit 0
fi

age_days=unknown
if [ -n "${epoch:-}" ] && [ "$epoch" -gt 0 ] 2>/dev/null; then
  age_days=$(( (now - epoch) / 86400 ))
fi

echo "commit=${commit:-unknown}"
echo "branch=${branch:-unknown}"
echo "mode=${mode:-unknown}"
echo "delivered=${delivered:-unknown}"
echo "source=${source:-unknown}"
echo "age_days=$age_days"
echo "origin=$origin"
