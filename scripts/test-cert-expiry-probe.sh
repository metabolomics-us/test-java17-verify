#!/usr/bin/env bash
# test-cert-expiry-probe.sh -- unit tests for the certificate expiry probe.
#
# Why this exists: every certificate on the head renews through certbot, and the
# failure this cluster has actually had is not "renewal failed loudly" -- it is a
# lineage whose authenticator is wrong (the --standalone lineages, which an
# unprivileged certbot cannot use), which produces no error at all until the
# certificate expires 90 days later. Days-remaining is the monitor that does not
# depend on the renewal machinery rating itself, and it is only worth having if
# the probe keeps reporting when one file is bad: a probe that dies on the first
# unreadable certificate leaves its stale textfile in place, and stale metrics
# with a healthy-looking days value are worse than no metrics.
#
# Real certificates, generated with openssl in a temp directory -- no fixtures,
# no stubs. The expired case is driven by --now rather than by a clock trick, so
# the arithmetic is what is being tested.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
P="$ROOT/ansible/roles/monitoring/files/cert-expiry-probe.py"
PY="$(command -v python3)"
fail=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
LIVE="$TMP/live"
mkdir -p "$LIVE"

pass(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

# mkcert NAME DAYS -- a self-signed certificate whose notAfter is DAYS from now.
mkcert(){
  local name="$1" days="$2" dir="$LIVE/$1"
  mkdir -p "$dir"
  openssl req -x509 -nodes -newkey rsa:2048 -keyout "$dir/privkey.pem" -out "$dir/cert.pem" \
    -days "$days" -subj "/CN=$name" >/dev/null 2>&1 || { bad "could not mint $name"; return; }
  cp "$dir/cert.pem" "$dir/fullchain.pem"
  printf '# HELP\n' > "$dir/README"
}

metric(){ # prom-file metric-name label-value-substring -> prints value
  "$PY" - "$1" "$2" "$3" <<'PY'
import re, sys
path, metric, cert = sys.argv[1], sys.argv[2], sys.argv[3]
pattern = re.compile(r'^%s\{cert="%s"\} (\S+)$' % (re.escape(metric), re.escape(cert)))
for line in open(path):
    m = pattern.match(line.strip())
    if m:
        print(m.group(1)); break
PY
}

echo "--- days-remaining for real certificates ---"
mkcert three.test 3
mkcert thirty.test 30
mkcert threehundred.test 300
out="$TMP/a.prom"
"$PY" "$P" --live-dir "$LIVE" --prom "$out" >"$TMP/a.stdout" 2>"$TMP/a.stderr" || bad "probe exited non-zero"
[ -f "$out" ] || bad "no textfile written"
[ -e "$out.tmp" ] && bad "left a .tmp behind" || pass "wrote by rename: no .tmp survivor"
d3="$(metric "$out" cert_expiry_days three.test)"
d30="$(metric "$out" cert_expiry_days thirty.test)"
d300="$(metric "$out" cert_expiry_days threehundred.test)"
[ -n "$d3" ] && [ -n "$d30" ] && [ -n "$d300" ] && pass "all three lineages reported" || bad "missing days series ($d3/$d30/$d300)"
"$PY" - "$d3" "$d30" "$d300" <<'PY' && pass "days order matches the minted lifetimes" || bad "days values not ordered: $d3 $d30 $d300"
import sys
a, b, c = (float(x) for x in sys.argv[1:4])
assert 2.0 <= a < 4.0, a
assert 29.0 <= b < 31.0, b
assert 299.0 <= c < 301.0, c
assert a < b < c
PY
grep -q '^cert_expiry_probe_up 1$' "$out" && pass "probe_up 1 when certificates were read" || bad "probe_up wrong"
grep -q '^cert_not_after_timestamp{cert="three.test"} [0-9]\+$' "$out" && pass "notAfter published as a timestamp too" || bad "no notAfter series"
grep -Eq 'three\.test +3\.[0-9]+ days +CRITICAL' "$TMP/a.stdout" || bad "operator summary missing: $(cat "$TMP/a.stdout")"
grep -q "threehundred.test" "$TMP/a.stdout" && pass "operator summary lists every lineage (what systemctl start shows)" || bad "$TMP/a.stdout"

echo "--- one unreadable certificate must not hide the others ---"
mkdir -p "$LIVE/broken.test"
printf 'this is not a certificate\n' > "$LIVE/broken.test/cert.pem"
out="$TMP/b.prom"
"$PY" "$P" --live-dir "$LIVE" --prom "$out" 2>"$TMP/b.stderr" || bad "probe exited non-zero on a bad file"
grep -q '^cert_parse_error{cert="broken.test"} 1$' "$out" && pass "the unreadable lineage reports itself" || bad "no parse_error series: $(grep parse_error "$out")"
grep -q '^cert_expiry_days{cert="thirty.test"}' "$out" && pass "the readable lineages are still reported" || bad "a bad file suppressed the good ones"
grep -q "broken.test" "$TMP/b.stderr" && pass "the reason goes to stderr (journal), not into a metric label" || bad "$TMP/b.stderr"

echo "--- a half-deleted lineage is not a certificate ---"
mkdir -p "$LIVE/dangling.test"           # directory, no cert.pem
out="$TMP/c.prom"
"$PY" "$P" --live-dir "$LIVE" --prom "$out" 2>"$TMP/c.stderr" || bad "probe failed"
grep -q 'dangling.test: no cert.pem' "$TMP/c.stderr" && pass "a directory without cert.pem is named on stderr" || bad "$TMP/c.stderr"
grep -q 'cert="dangling.test"' "$out" && bad "it was reported as a certificate anyway" || pass "it gets no certificate series"

echo "--- a required lineage that vanished is a finding ---"
out="$TMP/d.prom"
"$PY" "$P" --live-dir "$LIVE" --prom "$out" --required "gone.test,thirty.test" 2>/dev/null || bad "probe failed"
grep -q '^cert_present{cert="gone.test"} 0$' "$out" && pass "absent-but-required is emitted as 0, not as silence" || bad "$(grep cert_present "$out")"
grep -q '^cert_present{cert="thirty.test"} 1$' "$out" && pass "present-and-required is 1" || bad "$(grep cert_present "$out")"
grep -q '^cert_expiry_days{cert="gone.test"}' "$out" && bad "invented a days value for a missing certificate" || pass "no days value for a missing certificate"

echo "--- expiry arithmetic, driven by the clock rather than by waiting ---"
out="$TMP/e.prom"
future=$(( $(date +%s) + 400 * 86400 ))
"$PY" "$P" --live-dir "$LIVE" --prom "$out" --now "$future" 2>/dev/null || bad "probe failed"
d3="$(metric "$out" cert_expiry_days three.test)"
"$PY" - "$d3" <<'PY' && pass "an expired certificate reports negative days (so < 0 keeps alerting)" || bad "expired days: $d3"
import sys
assert float(sys.argv[1]) < -390.0, sys.argv[1]
PY
grep -q '^cert_expiry_probe_up 1$' "$out" && pass "expired is still a reading, not a probe failure" || bad "probe_up 0 on expiry"

echo "--- nothing readable says so instead of looking healthy ---"
empty="$TMP/empty"; mkdir -p "$empty"
out="$TMP/f.prom"
"$PY" "$P" --live-dir "$empty" --prom "$out" 2>/dev/null || bad "probe exited non-zero with nothing to read"
grep -q '^cert_expiry_probe_up 0$' "$out" && pass "probe_up 0 when no certificate was read" || bad "$(cat "$out")"
[ "$(grep -c '^cert_expiry_days' "$out")" = 0 ] && pass "no stale-looking days series left to scrape" || bad "emitted days series with nothing read"
out="$TMP/g.prom"
out="$TMP/g.prom"
"$PY" "$P" --live-dir "$TMP/no-such-dir" --prom "$out" 2>"$TMP/g.stderr"; rc=$?
[ "$rc" = 0 ] && grep -q '^cert_expiry_probe_up 0$' "$out" \
  && pass "a missing live dir is reported as up 0, and still exits 0 (a collector must not fail the timer)" || bad "rc=$rc $(cat "$out" 2>/dev/null)"

echo "--- an unreadable live dir is UNKNOWN, not MISSING ---"
# The head's /etc/letsencrypt/live is 0700 certbot:certbot, so a probe account that cannot
# traverse it sees nothing at all. Reporting every required lineage as `cert_present 0` then
# pages "the lineage was renamed or deleted" (CertLineageMissing) when the truth is a permission
# problem, and the operator goes looking for a naming change instead of an ACL. Presence has to
# be withheld, not asserted: parse_error 1 + no cert_present series is the honest pair.
# A regular file stands in for a directory the account cannot open -- it fails listdir() with an
# OSError for root and for a user, so this case is not skipped when the harness runs as root.
notadir="$TMP/not-a-dir"; printf 'not a directory\n' > "$notadir"
out="$TMP/i.prom"
"$PY" "$P" --live-dir "$notadir" --prom "$out" --required "denoise.test,ci.test" 2>"$TMP/i.stderr"; rc=$?
[ "$rc" = 0 ] && pass "still exits 0: a collector must not fail the timer" || bad "rc=$rc"
grep -q '^cert_parse_error{cert="denoise.test"} 1$' "$out" \
  && pass "an unreadable live dir marks required lineages unreadable" || bad "$(cat "$out")"
grep -q '^cert_present{cert="denoise.test"}' "$out" \
  && bad "asserted presence from a directory it could not read: $(grep cert_present "$out")" \
  || pass "presence withheld when the directory could not be read"
grep -q '^cert_expiry_probe_up 0$' "$out" && pass "up 0 alongside it" || bad "$(grep probe_up "$out")"
grep -q "UNREADABLE" "$TMP/i.stderr" || grep -q "cannot read" "$TMP/i.stderr" \
  && pass "the reason reaches stderr (the journal)" || bad "$(cat "$TMP/i.stderr")"

echo "--- no openssl in the environment cannot fabricate health ---"
mkdir -p "$TMP/emptybin"
out="$TMP/h.prom"
env PATH="$TMP/emptybin" "$PY" "$P" --live-dir "$LIVE" --prom "$out" 2>"$TMP/h.stderr" || bad "probe crashed when openssl was absent"
grep -q '^cert_expiry_probe_up 0$' "$out" && pass "with no openssl, up 0" || bad "$(grep probe_up "$out")"
grep -q '^cert_parse_error{cert="three.test"} 1$' "$out" && pass "each lineage says it could not be read" || bad "$(grep parse_error "$out")"
[ "$(grep -c '^cert_expiry_days' "$out")" = 0 ] && pass "no days series invented without openssl" || bad "days series present with no openssl"

[ "$fail" = 0 ] && echo "PASS: certificate expiry probe" || { echo "FAILURES: certificate expiry probe"; exit 1; }
