#!/usr/bin/env bash
# test-gate-override-audit.sh — the override auditor must find real overrides, must
# not invent them, and must refuse to report success when it could not look.
#
# WHY TESTED. ops/ci/gate-override-audit.py exists because main's rulesets allow an
# admin to merge over a red secret scan (operator decision, 2026-11-17;
# docs/runbooks/secret-scanning.md). Prevention on that path is gone, so detection IS
# the control, and a detector that manufactures reassurance is worse than none. This
# repo has been bitten by that exact shape before (#219: "no config drift" reported
# when the drift playbook had not completed), so every cannot-look path here is
# asserted loud rather than green.
#
# The date-coverage cases are the ones to look at. The first version of this tool
# hard-coded today's check names and flagged 86 of 52 historical PRs, all fiction:
# pr/secrets began 2026-11-17 and pr/gates 2026-11-10. ops/ci/required-contexts.tsv
# says when each control came into force, and the cases below pin both halves --
# a merge before a control existed must NOT be an override, and a merge after it
# existed must be one.
#
# HOW. Fixture replay, not mocks: the auditor runs over captured GitHub API response
# shapes (a pulls list plus per-head-commit status objects), the same convention as
# scripts/fixtures/woodpecker-options-*.json. No network, no token, no host, so this
# runs inside scripts/test-all.sh and therefore inside ci/woodpecker/*/gates.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AUDIT="$ROOT/ops/ci/gate-override-audit.py"
fail=0
ok(){ echo "  ok: $1"; }
no(){ echo "  FAIL: $1"; fail=1; }

[ -f "$AUDIT" ] || { echo "FAIL: $AUDIT missing"; exit 1; }
[ -f "$ROOT/ops/ci/required-contexts.tsv" ] || { echo "FAIL: ops/ci/required-contexts.tsv missing"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# A declaration with dates chosen for the fixture, so the in-force / not-yet-in-force
# boundary is exercised explicitly instead of inheriting production history.
req="$tmp/required.tsv"
# Timestamps, matching production: the boundary below is deliberately inside a single
# day, which is the granularity that fabricated eight overrides in the real audit.
printf 'merge gates\tci/woodpecker/pr/woodpecker\t2026-01-01T00:00:00Z\nmerge gates\tci/woodpecker/pr/gates\t2026-11-17T21:31:32Z\nsecret scan\tci/woodpecker/pr/secrets\t2026-11-17T21:31:32Z\n' > "$req"

fix="$tmp/fix"; mkdir -p "$fix/statuses"
cat > "$fix/pulls.json" <<'EOF'
[
  {"number":101,"title":"feat: predates the split; gate ran under the old name","state":"closed","merged_at":"2026-11-15T10:00:00Z",
   "base":{"ref":"main"},"merged_by":{"login":"alice"},"head":{"sha":"aaa1aaa1aaa1aaa1aaa1aaa1aaa1aaa1aaa1aaa1"}},
  {"number":102,"title":"fix: walked past a failing gate","state":"closed","merged_at":"2026-11-18T09:00:00Z",
   "base":{"ref":"main"},"merged_by":{"login":"bob"},"head":{"sha":"aaa2aaa2aaa2aaa2aaa2aaa2aaa2aaa2aaa2aaa2"}},
  {"number":103,"title":"chore: secret scan never reported but CI ran","state":"closed","merged_at":"2026-11-18T12:00:00Z",
   "base":{"ref":"main"},"merged_by":{"login":"carol"},"head":{"sha":"aaa3aaa3aaa3aaa3aaa3aaa3aaa3aaa3aaa3aaa3"}},
  {"number":106,"title":"docs: CI never ran on this head at all","state":"closed","merged_at":"2026-11-18T13:00:00Z",
   "base":{"ref":"main"},"merged_by":{"login":"erin"},"head":{"sha":"aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6"}},
  {"number":104,"title":"chore: closed without merging","state":"closed","merged_at":null,
   "base":{"ref":"main"},"merged_by":null,"head":{"sha":"aaa4aaa4aaa4aaa4aaa4aaa4aaa4aaa4aaa4aaa4"}},
  {"number":105,"title":"spike: merged to a side branch","state":"closed","merged_at":"2026-11-18T09:00:00Z",
   "base":{"ref":"feature-x"},"merged_by":{"login":"dave"},"head":{"sha":"aaa5aaa5aaa5aaa5aaa5aaa5aaa5aaa5aaa5aaa5"}},
  {"number":107,"title":"docs: ordinary merge, everything green","state":"closed","merged_at":"2026-11-18T14:00:00Z",
   "base":{"ref":"main"},"merged_by":{"login":"frank"},"head":{"sha":"aaa7aaa7aaa7aaa7aaa7aaa7aaa7aaa7aaa7aaa7"}},
  {"number":108,"title":"docs: same day as the split, hours before it","state":"closed","merged_at":"2026-11-17T10:00:00Z",
   "base":{"ref":"main"},"merged_by":{"login":"grace"},"head":{"sha":"aaa8aaa8aaa8aaa8aaa8aaa8aaa8aaa8aaa8aaa8"}},
  {"number":109,"title":"chore: same day as the split, minutes after it","state":"closed","merged_at":"2026-11-17T23:05:00Z",
   "base":{"ref":"main"},"merged_by":{"login":"heidi"},"head":{"sha":"aaa9aaa9aaa9aaa9aaa9aaa9aaa9aaa9aaa9aaa9"}}
]
EOF
# #101: the gate ran under its pre-split name, ci/woodpecker/pr/woodpecker, and passed.
# The audit must accept the name that was in force at the merge, not today's name.
cat > "$fix/statuses/aaa1aaa1aaa1aaa1aaa1aaa1aaa1aaa1aaa1aaa1.json" <<'EOF'
{"statuses":[{"context":"ci/woodpecker/pr/woodpecker","state":"success"}]}
EOF
# #102: the gate ran and said no.
cat > "$fix/statuses/aaa2aaa2aaa2aaa2aaa2aaa2aaa2aaa2aaa2aaa2.json" <<'EOF'
{"statuses":[{"context":"ci/woodpecker/pr/gates","state":"failure"},
             {"context":"ci/woodpecker/pr/secrets","state":"success"}]}
EOF
# #103: gates green, secret scan absent while sibling Woodpecker checks are present.
# A required check that never reports BLOCKS an ordinary merge, so this merged over it.
cat > "$fix/statuses/aaa3aaa3aaa3aaa3aaa3aaa3aaa3aaa3aaa3aaa3.json" <<'EOF'
{"statuses":[{"context":"ci/woodpecker/pr/gates","state":"success"}]}
EOF
# #106: not one Woodpecker status on the head commit.
echo '{"statuses":[]}' > "$fix/statuses/aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6.json"
# #108 and #109 straddle the secret scan's first run (21:31:32Z) INSIDE one calendar
# day. Day-granularity boundaries put both on the wrong side: in the real audit they
# fabricated eight overrides for merges earlier on the very day the check appeared.
cat > "$fix/statuses/aaa8aaa8aaa8aaa8aaa8aaa8aaa8aaa8aaa8aaa8.json" <<'EOF'
{"statuses":[{"context":"ci/woodpecker/pr/woodpecker","state":"success"}]}
EOF
cat > "$fix/statuses/aaa9aaa9aaa9aaa9aaa9aaa9aaa9aaa9aaa9aaa9.json" <<'EOF'
{"statuses":[{"context":"ci/woodpecker/pr/woodpecker","state":"success"},
             {"context":"ci/woodpecker/pr/gates","state":"success"}]}
EOF
cat > "$fix/statuses/aaa7aaa7aaa7aaa7aaa7aaa7aaa7aaa7aaa7aaa7.json" <<'EOF'
{"statuses":[{"context":"ci/woodpecker/pr/gates","state":"success"},
             {"context":"ci/woodpecker/pr/secrets","state":"success"}]}
EOF

echo "--- overrides over a captured fixture"
out="$(python3 "$AUDIT" --fixture-dir "$fix" --required "$req" 2>&1)"; rc=$?
echo "$out" | sed 's/^/    /'
[ "$rc" -eq 1 ] && ok "exit 1 when an unacknowledged override exists" \
                || no "exit $rc, expected 1 -- an override that does not fail the audit alerts nobody"
echo "$out" | grep -q '#102 merge gates: ci/woodpecker/pr/gates=failure' \
  && ok "flags the PR merged over a failing gate" \
  || no "missed #102 (gates=failure) -- the primary case this tool exists for"
echo "$out" | grep -q '#103 secret scan: ci/woodpecker/pr/secrets=absent (CI ran on this head' \
  && ok "flags the PR whose scan never reported while CI ran" \
  || no "missed #103 (absent while CI ran) -- a check that stopped running must not read as passing"
echo "$out" | grep -qE '(OVERRIDE|no-CI)[[:space:]]+#10[18]' \
  && no "reported #101 or #108 as a finding -- #108 merged 11h BEFORE the secret scan existed, the day-granularity regression" \
  || ok "does not retro-fit a control onto merges predating it (same-day boundary respected)"
echo "$out" | grep -q '#109 secret scan: ci/woodpecker/pr/secrets=absent' \
  && ok "flags #109, merged 90 minutes AFTER the same-day boundary, with the scan absent" \
  || no "missed #109 -- the boundary must cut both ways, or it is just a day-name guess"
echo "$out" | grep -qE 'OVERRIDE[[:space:]]+#10[457]' \
  && no "reported a clean, unmerged or off-main PR as an override" \
  || ok "no false positives on the clean, unmerged and off-main PRs"
nocicount="$(echo "$out" | grep -cE 'no-CI[[:space:]]+#106')"
[ "$nocicount" -eq 1 ] \
  && ok "reports the never-ran-on-this-head commit as one no-CI finding, not an override" \
  || no "no-CI case produced $nocicount lines (expected 1): $(echo "$out" | grep '#106' || echo '(absent)') -- one root cause must not read as several incidents"
echo "$out" | grep -q 'prs_audited=7 .*clean=3 .*overrides=3 no_ci=1' \
  && ok "counts agree with the fixture (7 audited, 3 clean, 3 overrides, 1 no-CI)" \
  || no "counts disagree with the fixture: $(echo "$out" | grep ran_at= || echo '(no summary line)')"
echo "$out" | grep -q 'ran_at=[0-9]\{4\}-' \
  && ok "prints proof of run (ran_at, statuses queried, verdict)" \
  || no "no proof-of-run line -- the #219 failure mode"

echo "--- a no-CI gap alone does not cry override"
mkdir -p "$tmp/noci/statuses"
cat > "$tmp/noci/pulls.json" <<'EOF'
[{"number":106,"title":"docs: CI never ran","state":"closed","merged_at":"2026-11-18T13:00:00Z",
  "base":{"ref":"main"},"merged_by":{"login":"erin"},"head":{"sha":"aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6"}}]
EOF
echo '{"statuses":[]}' > "$tmp/noci/statuses/aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6aaa6.json"
outn="$(python3 "$AUDIT" --fixture-dir "$tmp/noci" --required "$req" 2>&1)"; rcn=$?
{ [ "$rcn" -eq 0 ] && echo "$outn" | grep -q 'verdict=no-ci-gaps' && echo "$outn" | grep -q 'overrides=0'; } \
  && ok "no-CI reported as a coverage gap (verdict=no-ci-gaps, exit 0) rather than a false override" \
  || no "no-CI mishandled (exit $rcn): $(echo "$outn" | tail -1)"

echo "--- acknowledgement stays actionable without erasing anything"
printf '# reviewed overrides, TSV: PR<TAB>context<TAB>notes\n102\tci/woodpecker/pr/gates\tadmin-merge during the 2026-11-16 Woodpecker outage; re-ran the gate afterwards, clean\n' > "$tmp/acked.tsv"
out2="$(python3 "$AUDIT" --fixture-dir "$fix" --required "$req" --acked "$tmp/acked.tsv" 2>&1)"; rc2=$?
echo "$out2" | grep -qE 'OVERRIDE[[:space:]]+#102' && no "acknowledged #102 but still lists it as an open override" \
  || ok "acknowledged override no longer counted as open"
echo "$out2" | grep -qE 'ack[[:space:]]+#102' && ok "acknowledged override still printed -- acknowledging is not deleting" \
  || no "acknowledged override vanished from the output"
[ "$rc2" -eq 1 ] && ok "still exit 1 while #103 remains unreviewed" \
                 || no "exit $rc2, expected 1 while an unreviewed override remains"
printf '102\tci/woodpecker/pr/gates\toutage admin-merge, re-ran clean\n103\tci/woodpecker/pr/secrets\tres-scanned the range afterwards, no secret in diff\n109\tci/woodpecker/pr/secrets\tres-scanned the range afterwards, no secret in diff\n' > "$tmp/acked2.tsv"
python3 "$AUDIT" --fixture-dir "$fix" --required "$req" --acked "$tmp/acked2.tsv" >/dev/null 2>&1 \
  && ok "exit 0 once every override is reviewed and recorded" || no "exit non-zero with all overrides acknowledged"

echo "--- a reviewed no-CI gap closes out without becoming an override"
# A no-CI gap is the one finding class history can never repair: CI did not run on that
# head and no re-scan changes it. If acknowledging one were impossible the tracker would
# sit open forever over a 2026-09-25 webhook gap, and a tracker that is always red is a
# tracker that gets read as noise -- which is how a real override ships.
printf '102\tci/woodpecker/pr/gates\toutage admin-merge, re-ran clean\n103\tci/woodpecker/pr/secrets\tres-scanned, clean\n109\tci/woodpecker/pr/secrets\tres-scanned, clean\n106\tci/woodpecker/*\tCI could not have run: no webhook existed when this head was pushed\n' > "$tmp/acked3.tsv"
out3="$(python3 "$AUDIT" --fixture-dir "$fix" --required "$req" --acked "$tmp/acked3.tsv" 2>&1)"; rc3=$?
echo "$out3" | grep -qE 'ack[[:space:]]+#106' \
  && ok "an acknowledged no-CI gap is listed under ack, like an override" \
  || no "no-CI acknowledgement ignored: $(echo "$out3" | grep '#106' || echo '(no #106 line at all)')"
echo "$out3" | grep -qE 'no-CI[[:space:]]+#106' \
  && no "an acknowledged no-CI gap is still counted as an open gap" \
  || ok "acknowledged no-CI gap is not counted open"
{ [ "$rc3" -eq 0 ] && echo "$out3" | grep -q 'no_ci=0 acknowledged=4' && echo "$out3" | grep -q 'verdict=clean'; } \
  && ok "with every finding reviewed the audit says verdict=clean and exits 0" \
  || no "expected verdict=clean / exit 0, got exit $rc3: $(echo "$out3" | tail -1)"
# The ack for a no-CI gap must NOT be able to launder an override: same fixture, the
# no-CI line removed, and the red-gate merges have to come back.
printf '106\tci/woodpecker/*\tno webhook existed when this head was pushed\n' > "$tmp/acked4.tsv"
out4="$(python3 "$AUDIT" --fixture-dir "$fix" --required "$req" --acked "$tmp/acked4.tsv" 2>&1)"; rc4=$?
{ [ "$rc4" -eq 1 ] && echo "$out4" | grep -q 'overrides=3 no_ci=0'; } \
  && ok "acking the no-CI gap leaves the three real overrides red -- one key cannot silence the others" \
  || no "ack scope wrong (exit $rc4): $(echo "$out4" | tail -1)"

echo "--- all-zero CI coverage is inconclusive, not N coverage gaps on a green run"
# WHY THIS CASE EXISTS. no_ci exits 0 by design: one gap says a check was not in a
# position to block anything. But if the Woodpecker webhook dies, heads sit at
# "Expected", and the documented 2026-11-17 escape hatch (gh pr merge --admin so an
# outage cannot freeze the fix for the outage) turns that into N no-CI findings and a
# PASSING pipeline. "Nothing we looked at ever ran CI" is a statement about the
# auditor's sight, so it has to be inconclusive. Threshold is all-of-N with N>=3, never
# a bare count, so the rule does not depend on how big the window happens to be.
mk_dead() {  # $1 = dir, $2 = how many heads with zero CI status, $3 = optional green extra
  mkdir -p "$1/statuses"; : > "$1/pulls.json"
  local i sha n
  for i in $(seq 1 "$2"); do
    n=$((900 + i)); sha="$(printf 'd%.0f' "$i")ead$(printf '%033d' "$i")00000000000000000000000000000"
    sha="${sha:0:40}"
    printf '{"statuses":[]}' > "$1/statuses/$sha.json"
    if [ -s "$1/pulls.json" ]; then printf ',\n' >> "$1/pulls.json"; fi
    printf '{"number":%d,"title":"docs: dead window %d","state":"closed","merged_at":"2026-11-18T1%d:00:00Z","base":{"ref":"main"},"merged_by":{"login":"erin"},"head":{"sha":"%s"}}' "$n" "$i" "$i" "$sha" >> "$1/pulls.json"
  done
  if [ "${3:-}" = "green" ]; then
    printf ',\n{"number":950,"title":"docs: CI ran and passed","state":"closed","merged_at":"2026-11-18T19:00:00Z","base":{"ref":"main"},"merged_by":{"login":"frank"},"head":{"sha":"cafe000000000000000000000000000000000001"}}' >> "$1/pulls.json"
    printf '{"statuses":[{"context":"ci/woodpecker/pr/gates","state":"success"},{"context":"ci/woodpecker/pr/secrets","state":"success"}]}' > "$1/statuses/cafe000000000000000000000000000000000001.json"
  fi
  printf '[' > /tmp/_pfx && cat "$1/pulls.json" >> /tmp/_pfx && printf '\n]' >> /tmp/_pfx && mv /tmp/_pfx "$1/pulls.json"
}
mk_dead "$tmp/dead3" 3
outd="$(python3 "$AUDIT" --fixture-dir "$tmp/dead3" --required "$req" 2>&1)"; rcd=$?
echo "$outd" | sed 's/^/    /'
[ "$rcd" -eq 2 ] && ok "every audited head zero-CI exits 2, not 0" \
                 || no "all-zero CI exit $rcd, expected 2 -- a dead webhook must not read as a pass"
echo "$outd" | grep -q 'verdict=inconclusive' && ok "all-zero CI reports verdict=inconclusive" \
              || no "all-zero CI verdict was not inconclusive: $(echo "$outd" | grep verdict= || echo '(no summary)')"
echo "$outd" | grep -qE 'reason=[^ ]*zero-ci-status' && ok "names the rule that fired (reason=...zero-ci-status)" \
              || no "no reason given for the inconclusive verdict -- readers will hunt for it"
echo "$outd" | grep -q 'verdict=no-ci-gaps' && no "all-zero CI still reports no-ci-gaps" || ok "does not mislabel a dead pipeline as ordinary coverage gaps"

mk_dead "$tmp/dead2" 2
out2d="$(python3 "$AUDIT" --fixture-dir "$tmp/dead2" --required "$req" 2>&1)"; rc2d=$?
{ [ "$rc2d" -eq 0 ] && echo "$out2d" | grep -q 'verdict=no-ci-gaps'; } \
  && ok "two zero-CI heads stay no-ci-gaps/exit 0: the rule needs N>=3, not a bare count" \
  || no "threshold wrong at N=2 (exit $rc2d): $(echo "$out2d" | tail -1)"

mk_dead "$tmp/mixed" 3 green
outm="$(python3 "$AUDIT" --fixture-dir "$tmp/mixed" --required "$req" 2>&1)"; rcm=$?
{ [ "$rcm" -eq 0 ] && echo "$outm" | grep -q 'verdict=no-ci-gaps' && ! echo "$outm" | grep -q 'zero-ci-status'; } \
  && ok "CI that ran on SOME heads stays no-ci-gaps/exit 0: the rule is all-zero, not many" \
  || no "mixed population mishandled (exit $rcm): $(echo "$outm" | tail -1)"

# Acking every gap must not launder a dead pipeline: the acks speak to individual merges,
# not to the claim "CI ran somewhere in this window".
{ printf '901\tci/woodpecker/*\tack A\n902\tci/woodpecker/*\tack B\n903\tci/woodpecker/*\tack C\n'; } > "$tmp/ackdead.tsv"
outad="$(python3 "$AUDIT" --fixture-dir "$tmp/dead3" --required "$req" --acked "$tmp/ackdead.tsv" 2>&1)"; rcad=$?
{ [ "$rcad" -eq 2 ] && echo "$outad" | grep -q 'verdict=inconclusive' && echo "$outad" | grep -q 'no_ci=0 acknowledged=3'; } \
  && ok "all gaps acknowledged still exits 2 -- acks cannot certify a pipeline that never ran" \
  || no "acknowledgement laundering possible (exit $rcad): $(echo "$outad" | tail -1)"

echo "--- refusing to report a success it did not earn"
python3 "$AUDIT" --fixture-dir "$tmp/nosuchdir" --required "$req" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "missing fixture dir exits non-zero ($rc), not green" \
                || no "missing fixture dir exited 0 -- 'nothing found' indistinguishable from 'could not look'"
python3 "$AUDIT" --fixture-dir "$tmp/fix-missing-statuses" --required "$req" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "fixture without a statuses/ dir exits non-zero ($rc)" || no "incomplete fixture accepted"
printf 'merge gates\tci/woodpecker/pr/gates\t11/10/2026\n' > "$tmp/badreq.tsv"
python3 "$AUDIT" --fixture-dir "$fix" --required "$tmp/badreq.tsv" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "from-date that is not YYYY-MM-DD exits non-zero ($rc)" || no "bad from-date accepted"
printf '# nothing but a comment\n' > "$tmp/emptyreq.tsv"
python3 "$AUDIT" --fixture-dir "$fix" --required "$tmp/emptyreq.tsv" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "declaration listing no controls exits non-zero ($rc) instead of verdict=clean" \
                || no "empty control list reported clean -- a renamed workflow would look like this"
python3 "$AUDIT" --fixture-dir "$fix" --required "$tmp/nosuchreq.tsv" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "missing required-contexts table exits non-zero ($rc)" || no "missing declaration accepted"
printf 'not-a-pr-number\tci/woodpecker/pr/gates\n' > "$tmp/badack.tsv"
python3 "$AUDIT" --fixture-dir "$fix" --required "$req" --acked "$tmp/badack.tsv" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "malformed ack line exits non-zero ($rc) rather than silently un-flagging an override" \
                || no "malformed ack line accepted -- one typo would hide an override"
python3 "$AUDIT" --repo some/repo --required "$req" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "live mode without --since refuses ($rc) instead of auditing nothing and passing" \
                || no "live mode without --since exited 0 -- unbounded coverage claimed for free"
mkdir -p "$tmp/empty/statuses"; echo '[]' > "$tmp/empty/pulls.json"
oute="$(python3 "$AUDIT" --fixture-dir "$tmp/empty" --required "$req" 2>&1)"; rce=$?
if [ "$rce" -eq 0 ] && echo "$oute" | grep -q 'prs_audited=0 .*verdict=clean'; then
  ok "a genuinely empty window reports prs_audited=0 and passes, visibly"
else
  no "empty window mishandled (exit $rce): $(echo "$oute" | tail -1)"
fi

echo "--- $([ "$fail" -eq 0 ] && echo 'the auditor finds real red-gate merges, leaves history alone, and fails loudly when it cannot look' || echo 'SEE FAILURES ABOVE')"
exit "$fail"
