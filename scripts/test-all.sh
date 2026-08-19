#!/usr/bin/env bash
# test-all.sh — pre-merge gate: every offline test + ansible syntax/lint.
# Run from the repo root.  Exit 0 only if everything passes.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
fail=0
say(){ printf '\n=== %s ===\n' "$*"; }

say "shell test harnesses"
for t in scripts/test-*.sh; do
  [ "$t" = "scripts/test-all.sh" ] && continue
  echo "--- $t ---"
  bash "$t" || { echo "FAIL: $t"; fail=1; }
done

say "ansible syntax-check"
( cd ansible && ansible-playbook site.yml --syntax-check ) || { echo "FAIL: syntax-check site.yml"; fail=1; }
for p in ansible/playbooks/*.yml; do
  [ -e "$p" ] || continue
  case "$(basename "$p")" in _*) continue ;; esac   # _*.yml = import fragments / test harnesses, not standalone playbooks
  ( cd ansible && ansible-playbook "playbooks/$(basename "$p")" --syntax-check ) \
    || { echo "FAIL: syntax-check $p"; fail=1; }
done

say "ansible-lint"
if command -v ansible-lint >/dev/null 2>&1; then
  ( cd ansible && ansible-lint ) || { echo "FAIL: ansible-lint"; fail=1; }
else
  echo "WARN: ansible-lint not installed — skipping (install: pip3 install --user -r requirements-dev.txt)"
fi

[ "$fail" -eq 0 ] && echo -e "\nALL PASS" || { echo -e "\nFAILURES"; exit 1; }
