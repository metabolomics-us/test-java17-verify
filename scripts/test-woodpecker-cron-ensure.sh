#!/usr/bin/env bash
# test-woodpecker-cron-ensure.sh — offline cases for the cron declarator.
#
# WHY. #280 exists because a workflow that was merged, reviewed and green never fired:
# the `@daily` entry lives in Woodpecker's database, created by a human in a browser, and
# nothing in git says it should exist. `ops/ci/woodpecker-cron-ensure.py` puts the schedule
# in this repo and makes the server match it. These cases run with NO network and NO token;
# the live half is one operator command, documented in the runbook.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENS="$ROOT/ops/ci/woodpecker-cron-ensure.py"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
pass=0; failn=0
ok(){ echo "  ok: $*"; pass=$((pass+1)); }
no(){ echo "  FAIL: $*"; failn=$((failn+1)); }

echo "--- the declaration is in git and says what it schedules"
[ -f "$ENS" ] && ok "ops/ci/woodpecker-cron-ensure.py present" || { no "declarator missing"; exit 1; }
DECL="$ROOT/ops/ci/scheduled-jobs.tsv"
[ -f "$DECL" ] && ok "ops/ci/scheduled-jobs.tsv present" || { no "declaration missing"; exit 1; }
grep -q $'^gate-override-audit\t@daily\tmain\t.woodpecker/audit.yml' "$DECL" \
  && ok "the gate-override audit declares @daily on main against .woodpecker/audit.yml" \
  || no "the shipped declaration does not declare the audit as expected: $(grep -v '^#' "$DECL" | head -3)"

echo "--- the schedule would actually fire the workflow it names"
# A cron that fires a workflow which only triggers on pull_request runs NOTHING, forever,
# and reports success. The declarator checks the workflow's own trigger instead of trusting
# that a name implies behaviour -- this is the exact class of "green and doing nothing".
out="$(python3 "$ENS" --declaration "$DECL" --check-triggers 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "shipped declaration's workflow triggers on cron" || no "trigger check failed ($rc): $out"

printf 'dead-cron\t@daily\tmain\t.woodpecker/gates.yml\n' > "$tmp/pr-only.tsv"
out="$(python3 "$ENS" --declaration "$tmp/pr-only.tsv" --check-triggers 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -qiE 'no cron|not trigger.*cron|fires nothing|never fire'; } \
  && ok "a cron pointed at a pull_request-only workflow is refused, not accepted" \
  || no "pr-only cron accepted (exit $rc): $out"

printf 'x-cron\t@daily\tmain\t.woodpecker/nope.yml\n' > "$tmp/missing.tsv"
out="$(python3 "$ENS" --declaration "$tmp/missing.tsv" --check-triggers 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -q 'nope.yml'; } && ok "a declaration naming a missing workflow fails naming it" \
  || no "missing workflow accepted (exit $rc): $out"

echo "--- malformed declarations are fatal, and say which line"
printf '# comment\nbroken-no-schedule\n' > "$tmp/bad.tsv"
out="$(python3 "$ENS" --declaration "$tmp/bad.tsv" 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -qE 'bad\.tsv:2:|line 2'; } \
  && ok "a row with too few columns fails naming the file and line number" \
  || no "malformed row accepted (exit $rc): $out"

printf 'ok-cron\t\tmain\t.woodpecker/audit.yml\n' > "$tmp/nosched.tsv"
out="$(python3 "$ENS" --declaration "$tmp/nosched.tsv" 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -qi 'schedule'; } && ok "an empty schedule is refused" || no "empty schedule accepted (exit $rc)"

printf 'dup-cron\t@daily\tmain\t.woodpecker/audit.yml\ndup-cron\t@hourly\tmain\t.woodpecker/audit.yml\n' > "$tmp/dup.tsv"
out="$(python3 "$ENS" --declaration "$tmp/dup.tsv" 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -qi 'dup-cron'; } && ok "a duplicated cron name is refused (last-wins would silently pick)" \
  || no "duplicate name accepted (exit $rc): $out"

echo "--- no token: fail closed, before any network, and without inventing one"
# An unroutable URL proves the token check happens first: if it tried to connect, this
# would take a timeout and report a connection error instead of the token.
out="$(env -u WOODPECKER_TOKEN WOODPECKER_URL=http://127.0.0.1:1 python3 "$ENS" --declaration "$DECL" --apply 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -q 'WOODPECKER_TOKEN'; } \
  && ok "missing token exits 2 naming the variable, before touching the network" \
  || no "missing token mishandled (exit $rc): $out"

echo "--- dry-run is genuinely read-only and genuinely offline"
out="$(env WOODPECKER_TOKEN=pt-fake WOODPECKER_URL=http://127.0.0.1:1 python3 "$ENS" --declaration "$DECL" 2>&1)"; rc=$?
{ [ "$rc" -eq 0 ] && echo "$out" | grep -q 'gate-override-audit'; } \
  && ok "default (no --apply) plans without connecting: an unroutable URL still yields a plan" \
  || no "dry-run needed the network (exit $rc): $out"
echo "$out" | grep -qi 'dry-run' && ok "the plan says it is a plan" || no "plan output does not identify itself as dry-run"
echo "$out" | grep -q 'pt-fake' && no "the fake token leaked into output" || ok "token not echoed"

echo "--- the plan against what the server actually has (fixture, no HTTP)"
python3 - "$ENS" <<'PY' || exit 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ens", sys.argv[1])
m = importlib.util.module_from_spec(spec)
# Registered before exec: @dataclass resolves string annotations through sys.modules, so a
# module that is not in it yet raises AttributeError at class-creation time.
sys.modules["ens"] = m
spec.loader.exec_module(m)

decl = [m.Job("a", "@daily", "main", ".woodpecker/audit.yml"),
        m.Job("b", "@hourly", "main", ".woodpecker/audit.yml"),
        m.Job("c", "@daily", "main", ".woodpecker/audit.yml")]
have = [{"name": "b", "schedule": "@hourly", "branch": "main", "enabled": True},
        {"name": "c", "schedule": "@weekly", "branch": "main", "enabled": True},
        {"name": "d", "schedule": "@nightly", "branch": "main", "enabled": True}]
acts = m.plan(decl, have)
got = {a.name: a.action for a in acts}
assert got == {"a": "create", "b": "noop", "c": "patch", "d": "stray"}, got
why = {a.name: a.reason for a in acts}
assert "missing" in why["a"], why
# The reason must name BOTH the current and the wanted schedule. The implementation
# repr-quotes them so an empty schedule reads `'' != '@daily'` instead of vanishing, so the
# assertion tests the intent (both values present) rather than the quoting.
assert "@weekly" in why["c"] and "@daily" in why["c"], why
# A stray cron (in the server, not in git) is REPORTED, never deleted: something scheduled
# by hand may be somebody's incident workaround, and deleting a schedule is not this
# script's call to make unasked.
assert "not declared" in why["d"], why

# Disabled is drift even when the schedule matches: "it exists" is not "it fires".
acts = m.plan([m.Job("b", "@hourly", "main", ".woodpecker/audit.yml")],
              [{"name": "b", "schedule": "@hourly", "branch": "main", "enabled": False}])
assert acts[0].action == "patch" and "disabled" in acts[0].reason, acts[0].reason
# Wrong branch is drift too: a daily audit of the wrong branch audits nothing meaningful.
acts = m.plan([m.Job("b", "@hourly", "main", ".woodpecker/audit.yml")],
              [{"name": "b", "schedule": "@hourly", "branch": "legacy", "enabled": True}])
assert acts[0].action == "patch" and "branch" in acts[0].reason, acts[0].reason
print("  ok: plan computes create/noop/patch/stray with the reason each")
print("  ok: disabled or wrong-branch crons count as drift, not as satisfied")

# Schedules are compared as written. `@daily` and `0 0 * * *` mean the same instant, but
# normalising them would make the file a lie about what the server holds; the operator
# should see the difference and choose.
acts = m.plan([m.Job("e", "@daily", "main", ".woodpecker/audit.yml")],
              [{"name": "e", "schedule": "0 0 * * *", "branch": "main", "enabled": True}])
assert acts[0].action == "patch", acts[0].action
print("  ok: equivalent-but-differently-spelled schedule still reported as drift")
PY
[ $? -eq 0 ] || no "plan unit cases failed"

echo "--- a token can never leak through an error body"
python3 - "$ENS" <<'PY' || exit 1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ens", sys.argv[1])
m = importlib.util.module_from_spec(spec)
sys.modules["ens"] = m
spec.loader.exec_module(m)
tok = "pt-supersecretvalue123"
body = f'{{"message":"invalid token pt-supersecretvalue123 for repo"}}'
out = m.redact(f"HTTP 401 {body}", tok)
assert "pt-supersecretvalue123" not in out, out
assert "REDACTED" in out, out
print("  ok: a token echoed back by the server is redacted before printing")
PY
[ $? -eq 0 ] || no "redaction case failed"

echo
echo "woodpecker-cron-ensure: $pass passed, $failn failed"
[ "$failn" -eq 0 ]
