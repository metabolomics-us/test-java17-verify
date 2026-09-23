#!/usr/bin/env bash
# test-all.sh — pre-merge gate: every offline test + ansible syntax/lint.
# Run from the repo root.  Exit 0 only if everything passes.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
fail=0
say(){ printf '\n=== %s ===\n' "$*"; }
# STRICT_TOOLS=1 (set by the CI gate, ops/ci/woodpecker-gates.sh) turns a
# missing optional tool from a skip into a failure, so a broken toolchain can
# never produce a green run that checked less than it claims.
missing(){ if [ "${STRICT_TOOLS:-0}" = "1" ]; then echo "FAIL: $1 not installed (STRICT_TOOLS=1)"; fail=1
           else echo "WARN: $1 not installed — skipping${2:+ ($2)}"; fi; }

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
  missing ansible-lint "install: pip3 install --user -r requirements-dev.txt"
fi

say "shellcheck (warning and above) + bash -n"
mapfile -t shfiles < <(git ls-files '*.sh')
for f in "${shfiles[@]}"; do bash -n "$f" || { echo "FAIL: bash -n $f"; fail=1; }; done
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -S warning "${shfiles[@]}" && echo "ok: ${#shfiles[@]} scripts" \
    || { echo "FAIL: shellcheck"; fail=1; }
else
  missing shellcheck
fi

say "python py_compile"
mapfile -t pyfiles < <(git ls-files '*.py')
# Compile into a throwaway prefix so the checkout gets no __pycache__.
pyc="$(mktemp -d)"
PYTHONPYCACHEPREFIX="$pyc" python3 -m py_compile "${pyfiles[@]}" && echo "ok: ${#pyfiles[@]} files" \
  || { echo "FAIL: py_compile"; fail=1; }
rm -rf "$pyc"

[ "$fail" -eq 0 ] && echo -e "\nALL PASS" || { echo -e "\nFAILURES"; exit 1; }
