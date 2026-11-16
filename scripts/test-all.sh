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
  # --offline first. Without it, ansible-lint runs its OWN
  # `ansible-galaxy collection install -v -r requirements.yml -p <compat cache>`
  # on every run (and refreshes its JSON schemas), so a Galaxy 502 fails the
  # gate with no violation listed -- pipeline 63 on 2026-11-08, on a diff whose
  # every other step was green and whose rerun was green too. That download
  # also lands in ansible-lint's private cache rather than the directory the
  # gate installed into, which is why ansible warns "not part of the configured
  # Ansible collections paths". Offline means "resolve the collections already
  # installed", which ops/ci/woodpecker-gates.sh installs with 3 retries.
  # Verified on the CI toolchain (ansible-core 2.14.18 / ansible-lint 6.12.2):
  # --offline and the online run produce identical results -- same 276 files,
  # same 42 name[casing] warnings, same 0 failures, zero galaxy invocations.
  #
  # Retry online ONLY on the signature of collections genuinely missing here
  # (unresolvable module/action), so a developer laptop that never ran
  # `ansible-galaxy collection install -r requirements.yml` still gets a real
  # verdict -- and label that retry, because nobody must read it as a second
  # opinion on the code.
  run_lint() {
    if [ "${1:-offline}" = offline ]; then ( cd ansible && ansible-lint --offline )
    else ( cd ansible && ansible-lint ); fi
  }
  lint_log="$(mktemp)"
  if run_lint offline 2>&1 | tee "$lint_log"; then
    echo "ok: ansible-lint --offline (collections resolved locally, no Galaxy traffic)"
  elif grep -q "couldn't resolve module/action" "$lint_log"; then
    echo "NOTE: offline lint could not resolve every module, so the collections are"
    echo "      probably not installed here. Retrying online: that is a network path,"
    echo "      NOT a second lint verdict -- read the log above, not this line."
    run_lint online 2>&1 | tee "$lint_log" || { echo "FAIL: ansible-lint"; fail=1; }
  else
    echo "FAIL: ansible-lint"
    fail=1
  fi
  rm -f "$lint_log"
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
