#!/usr/bin/env bash
# test-gate-override-audit-notify.sh — the post-merge auditor must report, must not
# invent, and must be unable to call "could not look" a clean bill of health.
#
# WHY TESTED. ops/ci/gate-override-audit.py detects merges that landed over a red
# gate (operator decision 2026-11-17: admin bypass is allowed so a CI outage cannot
# freeze the fix for the outage). Detection is the whole control on that path, and
# #240 asked who tells ops when it fires. The answer shipped here is a scheduled run
# that publishes a tracking issue -- which adds a second failure mode: a scheduled
# job that stops running says nothing, and nothing is what clean looks like. So the
# cases below assert both directions: findings reported, compliant input passing, and
# every cannot-look path exiting loud.
#
# No mocks. The audit path replays GitHub API response shapes through the real
# auditor (same convention as scripts/test-gate-override-audit.sh). The HTTP calls
# themselves are covered by a live run recorded in the runbook, not by a stand-in
# server that would only ever agree with the client.
#
# Picked up by scripts/test-all.sh (the gate) by glob.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

# 1. The defaults must resolve. --required/--acked point at files in ops/ci/; a
#    default that drifted would make a nightly run die at 03:00 on a Monday nobody
#    is watching, which is indistinguishable from a quiet repo.
for f in ops/ci/gate-override-audit-notify.py ops/ci/gate-override-audit.py \
         ops/ci/required-contexts.tsv ops/ci/gate-overrides-acked.tsv \
         .woodpecker/audit.yml; do
  [ -s "$f" ] && ok "$f present" || bad "$f missing or empty"
done

# 2. The unit cases: verdicts, never-close, re-ping only on change, provenance.
unit_out=$(python3 ops/ci/test-gate-override-audit-notify.py 2>&1)
if grep -q "^OK$" <<<"$unit_out"; then
  ok "unit cases pass (verdict, never-close, never-close-on-inconclusive, provenance)"
else
  bad "unit cases failed -- full output, not a tail:"
  echo "$unit_out"
fi

# 3. Run the workflow command under strict mode without the credential. The
#    notifier must name the missing credential. A shell expansion error here
#    would exit before the notifier could report anything.
audit_command=$(sed -n "s/^ *- '\(python3 ops\/ci\/gate-override-audit-notify.py .*\)'$/\1/p" .woodpecker/audit.yml)
out=$(env -u GATE_AUDIT_TOKEN -u CI_PIPELINE_SOURCE bash -eu -c "$audit_command" 2>&1); rc=$?
if [ "$rc" -eq 2 ] && grep -Fq 'no token in $GATE_AUDIT_TOKEN' <<<"$out"; then
  ok "workflow reaches the notifier and fails closed when the credential is missing"
else
  bad "workflow exited $rc before reporting the missing credential: $(echo "$out" | tail -2)"
fi

# 4. An unbounded audit lies about coverage, so --since is required by the parser.
if python3 ops/ci/gate-override-audit-notify.py --dry-run >/dev/null 2>&1; then
  bad "missing --since was accepted"
else
  ok "--since is required; no unbounded audit"
fi

# 5. The audit workflow must not be reachable from a pull request. A workflow that
#    fires on both would let any PR write to the tracker and to issues in general.
if python3 - <<'PY'
import re, sys, pathlib
text = pathlib.Path('.woodpecker/audit.yml').read_text()
block = text.split('when:', 1)[1].split('steps:', 1)[0]
ev = re.findall(r'event:\s*\[?([^\]\n]+)', block)
branches = re.findall(r'branch:\s*(\S+)', block)
ok = (ev == ['push'] and branches == ['main'] and 'pull_request' not in block
      and 'cron' not in block and 'manual' not in block)
audit = text.split('  - name: audit\n', 1)[1]
binding = ('    environment:\n'
           '      GATE_AUDIT_TOKEN:\n'
           '        from_secret: gate_audit_token\n')
sys.exit(0 if ok and binding in audit and '    secrets:' not in audit else 1)
PY
then
  ok "audit.yml binds the repository credential on pushes to main only"
else
  bad "audit.yml has an invalid credential binding or trigger"
fi

# 6. The publisher must never write the acknowledgement file. Acking is a human act;
#    an agent that acks its own findings closes the loop nobody is supposed to close.
if python3 - <<'PY'
import ast, pathlib, sys
src = pathlib.Path('ops/ci/gate-override-audit-notify.py').read_text()
tree = ast.parse(src)
offenders = []
for n in ast.walk(tree):
    target = None
    if isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute) and n.func.attr == 'write_text':
        target = n
    elif (isinstance(n, ast.Call) and isinstance(n.func, ast.Name) and n.func.id == 'open'
          and len(n.args) > 1 and 'w' in ast.literal_eval(n.args[1])):
        target = n
    if target is not None and 'acked' in (ast.get_source_segment(src, target) or ''):
        offenders.append(ast.get_source_segment(src, target))
sys.exit(0 if not offenders else 1)
PY
then
  ok "nothing in the notifier writes the ack ledger "
else
  bad "the notifier writes to a file; the ack ledger is a human-only record"
fi

echo "--- $([ "$fail" -eq 0 ] && echo 'the post-merge auditor reports, stays silent only when it can see, and cannot ack its own findings' || echo 'SEE FAILURES ABOVE')"
exit "$fail"
