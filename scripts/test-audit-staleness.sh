#!/usr/bin/env bash
# test-audit-staleness.sh — the freshness rule for "did the scheduled audit run?".
#
# WHY THIS FILE EXISTS AT ALL. A scheduler cannot report its own absence: a cron that
# stopped firing emits nothing, and nothing is byte-identical to "clean". #277 carries a
# `Last run:` line, but reading it is a human errand, and a human errand is how three
# unexamined overrides sat for weeks. The remedy is to make the age of that timestamp a
# machine decision.
#
# WHERE THE TIMESTAMP COMES FROM IS DELIBERATELY NOT THIS MODULE'S PROBLEM. #279 is
# still deciding between a heartbeat file the cron commits to main and reading #277 over
# the API (which needs a token in every PR pipeline on a private repo). Those differ in
# privilege, not in arithmetic, so the caller supplies the timestamp and this decides
# only whether it is fresh. Every case below injects `now`, so no test depends on the
# wall clock and none of them can drift.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$ROOT/ops/ci/audit-staleness.py"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
pass=0; failn=0
ok(){ echo "  ok: $*"; pass=$((pass+1)); }
no(){ echo "  FAIL: $*"; failn=$((failn+1)); }
run(){ python3 "$CHECK" "$@" 2>&1; }

echo "--- the checker exists and refuses to guess its own input"
[ -f "$CHECK" ] && ok "ops/ci/audit-staleness.py present" || { no "checker missing"; exit 1; }

out="$(run --now 2026-11-19T00:00:00Z --grace-days 45)"; rc=$?
echo "$out" | sed 's/^/    /'
[ "$rc" -eq 1 ] && ok "no timestamp at all exits 1 (fail closed), not 0" \
                || no "missing input exited $rc -- an absent heartbeat read as fresh"
echo "$out" | grep -qi 'no-last-run' && ok "says the input was absent" || no "does not name the missing input"

echo "--- fresh, at the boundary, and past it"
out="$(run --last-run-iso 2026-11-18T00:00:00Z --now 2026-11-19T00:00:00Z --grace-days 45)"; rc=$?
[ "$rc" -eq 0 ] && ok "1 day old with 45 day grace is fresh" || no "fresh run exited $rc: $(echo "$out"|tail -1)"

# Exactly-at-grace PASSES: the rule is "strictly older than grace fails", stated here
# because a boundary nobody wrote down becomes two implementations in two reviewers' heads.
out="$(run --last-run-iso 2026-10-05T00:00:00Z --now 2026-11-19T00:00:00Z --grace-days 45)"; rc=$?
[ "$rc" -eq 0 ] && ok "exactly 45 days old passes (rule: strictly greater fails)" \
                || no "boundary case exited $rc: $(echo "$out"|tail -1)"

out="$(run --last-run-iso 2026-10-04T23:59:59Z --now 2026-11-19T00:00:00Z --grace-days 45)"; rc=$?
[ "$rc" -eq 1 ] && ok "one second past grace fails" || no "one second past grace exited $rc"

out="$(run --last-run-iso 2026-09-01T00:00:00Z --now 2026-11-19T00:00:00Z)"; rc=$?
echo "$out" | sed 's/^/    /'
{ [ "$rc" -eq 1 ] && echo "$out" | grep -qi 'stale'; } && ok "79 days old fails against the 45 day default" \
  || no "default grace did not catch a 79 day old run (exit $rc)"
echo "$out" | grep -q -- '--since auto' && ok "failure names the remedy to run by hand" \
  || no "failure does not say what to do about it"

echo "--- unreadable or ambiguous timestamps fail closed, and say which"
out="$(run --last-run-iso 'yesterday' --now 2026-11-19T00:00:00Z)"; rc=$?
{ [ "$rc" -eq 1 ] && echo "$out" | grep -qi 'unparseable'; } && ok "unparseable timestamp exits 1 naming it" \
  || no "unparseable timestamp exited $rc: $(echo "$out"|tail -1)"

# A timestamp with no offset is a different instant in every reviewer's timezone. Refuse
# it rather than pick one: a heartbeat read 12 hours wrong can hide a 45 day gap.
out="$(run --last-run-iso '2026-11-18T00:00:00' --now 2026-11-19T00:00:00Z)"; rc=$?
{ [ "$rc" -eq 1 ] && echo "$out" | grep -qiE 'timezone|offset'; } && ok "naive timestamp (no offset) is refused" \
  || no "naive timestamp accepted (exit $rc)"

# now < last_run is a broken clock, and "age" of a negative number is not evidence of
# freshness. Fail, and say skew, so nobody chases a fake-stale report.
out="$(run --last-run-iso 2026-11-20T00:00:00Z --now 2026-11-19T00:00:00Z)"; rc=$?
{ [ "$rc" -eq 1 ] && echo "$out" | grep -qi 'skew'; } && ok "clock skew fails rather than passing" \
  || no "now before last_run exited $rc -- a skewed clock must not read as fresh"

echo "--- the (a) heartbeat-file shape, without deciding (a)"
printf '2026-11-18T00:00:00Z\n' > "$tmp/bare.txt"
out="$(run --last-run-file "$tmp/bare.txt" --now 2026-11-19T00:00:00Z)"; rc=$?
[ "$rc" -eq 0 ] && ok "bare ISO in a file is read" || no "bare ISO file exited $rc: $(echo "$out"|tail -1)"

printf '{"ran_at": "2026-11-18T00:00:00Z", "verdict": "clean"}\n' > "$tmp/hb.json"
out="$(run --last-run-file "$tmp/hb.json" --now 2026-11-19T00:00:00Z)"; rc=$?
[ "$rc" -eq 0 ] && ok "JSON heartbeat file is read (ran_at)" || no "JSON heartbeat exited $rc: $(echo "$out"|tail -1)"

printf 'not json at all\n' > "$tmp/bad.json"
out="$(run --last-run-file "$tmp/bad.json" --now 2026-11-19T00:00:00Z)"; rc=$?
{ [ "$rc" -eq 1 ] && echo "$out" | grep -q 'bad.json'; } && ok "malformed heartbeat file fails naming the file" \
  || no "malformed heartbeat exited $rc: $(echo "$out"|tail -1)"

out="$(run --last-run-file "$tmp/nope.json" --now 2026-11-19T00:00:00Z)"; rc=$?
{ [ "$rc" -eq 1 ] && echo "$out" | grep -q 'nope.json'; } && ok "missing heartbeat file fails naming the path" \
  || no "missing file exited $rc without naming the input it could not read"

out="$(run --last-run-file "$ROOT/ops/ci" --now 2026-11-19T00:00:00Z)"; rc=$?
{ [ "$rc" -eq 1 ] && echo "$out" | grep -q 'ops/ci'; } && ok "an unreadable (directory) heartbeat fails naming it" \
  || no "unreadable input exited $rc"

echo "--- machine-readable output for a caller that has to forward the reason"
# stdout alone, because --json has to be parseable by whatever wires this up: the remedy
# line goes to stderr, and a helper that smears the two together would have "proved" this
# broken while it worked.
out="$(python3 "$CHECK" --last-run-iso 2026-09-01T00:00:00Z --now 2026-11-19T00:00:00Z \
        --json 2>"$tmp/json-err.txt")"; rc=$?
echo "$out" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['ok'] is False, d
assert 'stale' in d['reason'], d
assert d['grace_days'] == 45, d
" && ok "--json carries ok/reason/grace_days" || no "--json shape wrong: $out"
[ "$rc" -eq 1 ] && ok "--json still exits 1 when not fresh" || no "--json exit was $rc"
grep -q -- '--since auto' "$tmp/json-err.txt" \
  && ok "the remedy is on stderr, so stdout stays parseable JSON" \
  || no "remedy line missing from stderr (or stdout is polluted)"

out="$(run --help)"; rc=$?
echo "$out" | grep -q -- '--last-run-iso' && ok "--help documents the caller-supplied source" || no "--help missing"
echo "$out" | grep -qi 'not wired' && ok "--help states plainly that the source decision is still open" \
  || no "--help does not say the checker is unwired (a reader will assume it gates merges)"

echo
echo "audit-staleness: $pass passed, $failn failed"
[ "$failn" -eq 0 ]
