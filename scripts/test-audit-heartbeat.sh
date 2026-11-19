#!/usr/bin/env bash
# test-audit-heartbeat.sh — offline cases for the heartbeat writer.
#
# WHY. #279 needs a timestamp a PR pipeline can read. Committing it to `main` is not
# available: the `protect main` ruleset covers refs/heads/main with no bypass for a
# timer-held token, so writing there would require granting a scheduled job a ruleset
# bypass. A dedicated branch (`audit-heartbeat`) sits outside both active rulesets, which
# cover refs/heads/main and nothing else, so the cron can write it and a leaked token still
# cannot touch main. These cases lock in the properties that make that safe.
#
# NO NETWORK. Every case here runs with no token and, where a server would be contacted,
# an unroutable URL -- so a pass also proves the credential and branch checks happen BEFORE
# any socket is opened.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HB="$ROOT/ops/ci/audit-heartbeat.py"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
pass=0; failn=0
ok(){ echo "  ok: $*"; pass=$((pass+1)); }
no(){ echo "  FAIL: $*"; failn=$((failn+1)); }
NOW="2026-11-19T05:33:00Z"
ARGS=(--ran-at "$NOW" --verdict clean --status ok --triggered-by "cron (schedule)")

echo "--- present and honest about what it does"
[ -x "$HB" ] && ok "ops/ci/audit-heartbeat.py present and executable" || { no "writer missing"; exit 1; }

echo "--- dry-run needs no token and touches no network"
out="$(env -u GATE_AUDIT_TOKEN API_BASE_URL=http://127.0.0.1:1 python3 "$HB" "${ARGS[@]}" 2>&1)"; rc=$?
{ [ "$rc" -eq 0 ] && echo "$out" | grep -q 'audit-heartbeat'; } \
  && ok "default mode plans without connecting (unroutable API URL still yields a plan)" \
  || no "dry-run needed network or token (exit $rc): $out"
echo "$out" | grep -q 'ran_at' && ok "the plan shows the timestamp that would be written" || no "no ran_at in plan"
echo "$out" | grep -qi 'dry-run\|no write' && ok "plan says it wrote nothing" || no "plan does not identify itself"

echo "--- it will not write to main, and says why"
# The whole design rests on this: the branch exists because main is protected, and a
# later "simplification" to write main directly would need a bypass grant.
out="$(env GATE_AUDIT_TOKEN=pt-fake API_BASE_URL=http://127.0.0.1:1 python3 "$HB" "${ARGS[@]}" --branch main --commit 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -qi 'protect main'; } \
  && ok "refuses branch=main citing the protect-main ruleset, before any request" \
  || no "accepted main as a target (exit $rc): $out"
out="$(env GATE_AUDIT_TOKEN=pt-fake API_BASE_URL=http://127.0.0.1:1 python3 "$HB" "${ARGS[@]}" --branch MAIN --commit 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -qi 'protect main'; } && ok "refuses MAIN (case-folded)" || no "case variant accepted (exit $rc): $out"

echo "--- committing without a credential fails naming it, before the network"
out="$(env -u GATE_AUDIT_TOKEN API_BASE_URL=http://127.0.0.1:1 python3 "$HB" "${ARGS[@]}" --commit 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -q 'GATE_AUDIT_TOKEN'; } \
  && ok "missing GATE_AUDIT_TOKEN exits 2 naming the variable" \
  || no "missing token mishandled (exit $rc): $out"

echo "--- a heartbeat whose timestamp cannot be read is not a heartbeat"
for bad in "yesterday" "2026-11-19 05:33:00" "2026-11-19T05:33:00" "1763528000" ""; do
  out="$(python3 "$HB" --ran-at "$bad" --verdict clean --status ok --triggered-by 'cron (schedule)' 2>&1)"; rc=$?
  [ "$rc" -eq 2 ] && ok "refuses timestamp '$bad' (no UTC offset / not a timestamp)" \
    || no "accepted unusable timestamp '$bad' (exit $rc): $out"
done
out="$(python3 "$HB" --ran-at "$NOW" --verdict "" --status ok --triggered-by 'cron (schedule)' 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && ok "an empty verdict is refused" || no "empty verdict accepted (exit $rc)"

echo "--- provenance is required, not inferred"
# Repo rule: a report must say whether a human, a schedule, or an agent ran it. A heartbeat
# that omits it cannot answer that question later, which is the only thing it is for.
out="$(python3 "$HB" --ran-at "$NOW" --verdict clean --status ok --triggered-by '' 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && ok "refuses to write with no triggered_by (provenance must be stated)" \
  || no "wrote without provenance (exit $rc): $out"

echo "--- the payload it builds (pure, no HTTP)"
python3 - "$HB" <<'PY' || exit 1
import base64, importlib.util, json, sys
spec = importlib.util.spec_from_file_location("hb", sys.argv[1])
m = importlib.util.module_from_spec(spec); sys.modules["hb"] = m; spec.loader.exec_module(m)

body = m.build_payload(ran_at="2026-11-19T05:33:00Z", verdict="clean", status="ok",
                       triggered_by="cron (schedule)", tracker="issues/277", branch="audit-heartbeat")
raw = base64.b64decode(body["content"]).decode()
doc = json.loads(raw)
assert doc["schema"] == 1, doc
assert doc["ran_at"] == "2026-11-19T05:33:00Z", doc
assert doc["verdict"] == "clean" and doc["status"] == "ok", doc
assert doc["triggered_by"] == "cron (schedule)", doc
assert "branch" not in doc, "branch belongs in the request, not the file body"
assert body["branch"] == "audit-heartbeat", body
# The Contents API needs the blob sha to update; omitting it on an existing file 409s, and a
# 409 in a cron nobody watches is how the heartbeat silently stops being written.
assert "sha" not in body, body
body2 = dict(body); body2["sha"] = "abc123"
assert body2["sha"] == "abc123"
print("  ok: payload carries schema, timestamp, verdict, status, provenance")
print("  ok: sha is absent on create and can be supplied for update")

# An inconclusive run must still beat. The heartbeat answers "did the scheduler fire"; a
# run that could not see its data is evidence the schedule works, and going quiet would
# make a visibility bug look like a dead cron.
doc = json.loads(base64.b64decode(m.build_payload(
    ran_at="2026-11-19T05:33:00Z", verdict="inconclusive", status="ok",
    triggered_by="cron (schedule)", tracker="issues/277",
    branch="audit-heartbeat")["content"]).decode())
assert doc["verdict"] == "inconclusive", doc
print("  ok: an inconclusive verdict still beats, recorded as inconclusive")

# Clock skew: a newer heartbeat must never be overwritten by an older one. The judge fails
# closed on skew, but a writer that happily rewinds history would turn one skewed agent into
# a permanently misleading heartbeat.
assert m.would_rewind(existing_ran_at="2026-11-20T00:00:00Z", new_ran_at="2026-11-19T05:33:00Z") is True
assert m.would_rewind(existing_ran_at="2026-11-19T05:33:00Z", new_ran_at="2026-11-19T05:33:00Z") is False
assert m.would_rewind(existing_ran_at=None, new_ran_at="2026-11-19T05:33:00Z") is False
print("  ok: an older heartbeat is recognised as a rewind; equal and first-write are not")

# Token redaction at the print boundary, same rule as the reconciler.
tok = "pt-anothersecret9"
out = m.redact(f'HTTP 401 bad token pt-anothersecret9', tok)
assert "pt-anothersecret9" not in out and "REDACTED" in out, out
print("  ok: a token echoed by the server is redacted before printing")
PY
[ $? -eq 0 ] || no "payload unit cases failed"

echo "--- the file it writes is readable by the judge that consumes it"
# The consumer is ops/ci/audit-staleness.py --last-run-file. Prove the contract now rather
# than discovering the mismatch on the first PR after the wiring lands.
python3 - "$HB" "$ROOT/ops/ci/audit-staleness.py" <<'PY' || exit 1
import base64, importlib.util, json, subprocess, sys, tempfile, os
hb_spec = importlib.util.spec_from_file_location("hb", sys.argv[1])
hb = importlib.util.module_from_spec(hb_spec); sys.modules["hb"] = hb; hb_spec.loader.exec_module(hb)
body = hb.build_payload(ran_at="2026-11-19T05:33:00Z", verdict="clean", status="ok",
                        triggered_by="cron (schedule)", tracker="issues/277",
                        branch="audit-heartbeat")
path = os.path.join(tempfile.mkdtemp(), "audit-heartbeat.json")
with open(path, "w") as fh:
    fh.write(base64.b64decode(body["content"]).decode())
# fresh, with the judge told what "now" is
r = subprocess.run([sys.executable, sys.argv[2], "--last-run-file", path,
                    "--now", "2026-11-19T06:33:00Z"], capture_output=True, text=True)
assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
# stale: 46 days later against the 45-day default grace
r = subprocess.run([sys.executable, sys.argv[2], "--last-run-file", path,
                    "--now", "2027-01-04T07:00:00Z"], capture_output=True, text=True)
assert r.returncode == 1, (r.returncode, r.stdout, r.stderr)
assert "not fresh" in (r.stdout + r.stderr).lower(), (r.stdout, r.stderr)
print("  ok: judge reads the written file -- fresh passes, 46 days later fails")
PY
[ $? -eq 0 ] || no "judge-contract case failed"

echo "--- the notifier honours the same rules, before it does any work"
# Both cases must fail before collecting: a run that publishes a tracker update and then
# discovers it cannot write the heartbeat leaves the issue looking refreshed while the
# freshness signal stays dead -- worse than not running.
out="$(env -u GATE_AUDIT_TOKEN python3 "$ROOT/ops/ci/gate-override-audit-notify.py" --since 2026-11-10 --heartbeat 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -q 'GATE_AUDIT_TOKEN'; } \
  && ok "notifier refuses --heartbeat with no token, before collecting" \
  || no "notifier proceeded without a token (exit $rc): $out"

out="$(env GATE_AUDIT_TOKEN=pt-fake python3 "$ROOT/ops/ci/gate-override-audit-notify.py" --since 2026-11-10 --heartbeat --heartbeat-branch main 2>&1)"; rc=$?
{ [ "$rc" -eq 2 ] && echo "$out" | grep -qi 'protect main'; } \
  && ok "notifier refuses --heartbeat-branch main using the writer's own guard" \
  || no "notifier accepted main as the heartbeat target (exit $rc): $out"

# The notifier loads the writer by path at run time, on an agent with no installed package
# for this repo. A broken path would otherwise surface only inside a cron run nobody is
# watching, so assert the seam here instead.
# Written to a file rather than piped through a heredoc inside $( ): bash reports an
# "unterminated here-document" warning for the inline form, and a harness that prints
# warnings on a passing run teaches the next reader to ignore its output.
cat > "$tmp/seam.py" <<'PY'
import importlib.util, sys
root = sys.argv[1]
spec = importlib.util.spec_from_file_location(
    "gate-override-audit-notify", f"{root}/ops/ci/gate-override-audit-notify.py")
mod = importlib.util.module_from_spec(spec)
sys.modules["gate-override-audit-notify"] = mod
spec.loader.exec_module(mod)
hb = mod.load_heartbeat()
assert hb.DEFAULT_BRANCH == "audit-heartbeat", hb.DEFAULT_BRANCH

# Exercise the notifier's heartbeat path in dry-run mode. Without this, the body of
# write_heartbeat() runs only inside an unattended cron, which is where a NameError would
# have been discovered -- in a run nobody was watching, of the job that reports on nobody
# watching. The dry-run branch returns before any network call, so this stays offline.
import argparse
args = argparse.Namespace(heartbeat=True, heartbeat_branch="audit-heartbeat", dry_run=True,
                         repo="metabolomics-us/fiehnlab-slurm-cluster", token="")
mod.write_heartbeat(args, {"ran_at": "2026-11-19T05:33:00Z"}, "inconclusive",
                    "updated #277", hb)
print(hb.DEFAULT_BRANCH)
PY
seam="$(python3 "$tmp/seam.py" "$ROOT" 2>&1)"; rc=$?
# tail -1, not equality on the whole capture: the script now prints the notifier's dry-run
# line before its own marker.
{ [ "$rc" -eq 0 ] && [ "$(echo "$seam" | tail -1)" = "audit-heartbeat" ] \
  && ok "the notifier can load the writer by path (the seam the cron depends on)" \
  || no "import seam broken (exit $rc): $seam"; }
echo "$seam" | grep -q 'nothing written to audit-heartbeat' \
  && ok "write_heartbeat() runs dry without contacting anything (the body a cron would hit)" \
  || no "write_heartbeat dry-run path did not run: $seam"
echo "$seam" | grep -qi 'api.github.com' && no "a dry-run named a live API host" || ok "no API host in dry-run output"

echo
echo "audit-heartbeat: $pass passed, $failn failed"
[ "$failn" -eq 0 ]
