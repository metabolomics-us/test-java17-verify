#!/usr/bin/env bash
# test-kickstart-credentials.sh — no credential material in a kickstart, and no
# account that becomes unreachable because of it.
#
# WHY. provision/kickstart/ is the most widely readable place a credential can
# live in this repo. A kickstart is fetched unauthenticated over the cluster
# fabric while a machine installs (install-assets-http.service serves
# /srv/provision to 192.168.5.0/24; the workstation recipe in the kickstart
# headers serves it the same way), and it sits in git, so its audience is anyone
# with repo read access plus every clone, fork, mirror and CI cache -- forever,
# whether or not the file is ever served again.
#
# Until 2026-11-18 it held a crypt(3) SHA-512 hash for the wheel member `admin`
# (provision/kickstart/head-kvm-node-12.ks:11), with a comment reasoning that
# this was safe because the plaintext was not committed. That reasoning is
# backwards: the hash IS the offline-attack artifact, glibc SHA-512-crypt at the
# default 5000 rounds is a dictionary attack waiting to happen on commodity GPUs,
# and the account it protects is an admin on the head node that the head-rebuild
# runbook (docs/install-guide.html, docs/runbooks/tutorial/02-bootstrap-head.md)
# recreates on every DR rebuild.
#
# ci/woodpecker/pr/secrets passed that file, and correctly so: betterleaks looks
# for credential-shaped tokens and entropy, and a bare $6$… hash is neither
# (metabolomics-us/fiehnlab-slurm-cluster#269 ask 4). This is the check that
# covers the gap, written as an invariant of this directory rather than a
# general-purpose secret scanner.
#
# HOW. Three invariants over every *.ks / *.ks.j2 in provision/kickstart/:
#   1. no crypt(3) hash literal, in any recognised hash id (incl. rounds= form);
#   2. --iscrypted is allowed only when its value is a Jinja expression, i.e. it
#      is injected at render time from the vault and never stored here -- and in
#      a static .ks, where nothing is rendered, --iscrypted is simply refused;
#   3. every account the kickstart creates must still be reachable without a
#      stored password, i.e. it carries an sshkey. Deleting a hash and locking
#      the admin out of a documented `ssh admin@<head>` recovery step is not a
#      fix, it is an outage with extra steps.
# Plus fail-closed: a missing or empty kickstart directory FAILs instead of
# reporting a green run that examined nothing.
#
# The checker is required to prove it can fail: --self-test feeds it a
# deliberately bad kickstart and a compliant one and demands the bad one is
# rejected and the good one accepted. A scanner that silently matches nothing is
# the failure mode this repo already filed for drift checks (#219: "reports no
# config drift when the drift playbook never completed"), so it is tested, not
# trusted.
#
# No network, no host, no ansible, no vault. Runs inside scripts/test-all.sh and
# therefore inside ci/woodpecker/*/gates automatically.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KS_DIR="${1:-$ROOT/provision/kickstart}"
fail=0
ok(){ echo "  ok: $1"; }
no(){ echo "  FAIL: $1"; fail=1; }

# scan <dir> <label> — prints TSV "OK|FAIL\tsubject\tdetail" on stdout.
scan(){
  local dir="$1"
  python3 - "$dir" <<'PY'
import os, re, sys

d = sys.argv[1]
CRYPT = re.compile(
    r'\$(?:1|2a|2b|2y|4|5|6|7)\$(?:rounds=\d+\$)?[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{20,}')
USER  = re.compile(r'^\s*user\b.*?--name=?([A-Za-z0-9_.-]+)')
SSHKEY = re.compile(r'^\s*sshkey\b.*?--username=?([A-Za-z0-9_.-]+)')

def emit(v, subj, detail):
    print("%s\t%s\t%s" % (v, subj, detail))

if not os.path.isdir(d):
    emit("FAIL", d, "kickstart directory not found (fail closed)")
    sys.exit(0)

files = sorted(f for f in os.listdir(d) if f.endswith(".ks") or f.endswith(".ks.j2"))
if not files:
    emit("FAIL", d, "no *.ks / *.ks.j2 found in the kickstart directory (fail closed)")
    sys.exit(0)

for fn in files:
    path = os.path.join(d, fn)
    templated = fn.endswith(".j2")
    with open(path, encoding="utf-8", errors="replace") as fh:
        lines = fh.read().splitlines()

    hits = 0
    for n, line in enumerate(lines, 1):
        for m in CRYPT.finditer(line):
            hits += 1
            h = m.group(0)
            emit("FAIL", "%s:%d" % (fn, n),
                 "crypt(3) hash literal %s…%s stored in a file whose audience is "
                 "repo readers plus every clone and CI cache -- render it from the "
                 "vault or drop it" % (h[:6], h[-4:]))
        low = line.lower()
        if "--iscrypted" in low or "--plaintext" in low:
            jinja = "{{" in line and "}}" in line
            if templated and jinja:
                emit("OK", "%s:%d" % (fn, n), "password injected from a variable at render time")
            elif templated:
                emit("FAIL", "%s:%d" % (fn, n),
                     "--iscrypted/--plaintext with a literal value in a template; "
                     "inject it (e.g. \"{{ vault_…_hash | mandatory }}\") so the "
                     "credential never lands in git")
            else:
                emit("FAIL", "%s:%d" % (fn, n),
                     "--iscrypted/--plaintext in a static (non-rendered) kickstart; "
                     "there is no way for this to be anything but a stored credential")

    if hits == 0:
        emit("OK", fn, "no crypt(3) hash literal")

    keys = {m.group(1) for line in lines for m in [SSHKEY.match(line)] if m}
    for line in lines:
        m = USER.match(line)
        if not m:
            continue
        name = m.group(1)
        if name in keys:
            emit("OK", fn, "account %s is reachable by sshkey" % name)
        else:
            emit("FAIL", fn,
                 "account %s is created with no sshkey -- whatever removes a "
                 "credential must not also remove the account's only path in" % name)

    if "rootpw" in "\n".join(lines):
        rp = [l for l in lines if l.strip().startswith("rootpw")]
        locked = any("--lock" in l for l in rp)
        injected = all("{{" in l for l in rp)
        if locked:
            emit("OK", fn, "rootpw --lock")
        elif injected:
            emit("OK", fn, "root password supplied at render time, not stored")
        else:
            emit("FAIL", fn, "rootpw sets a stored value without --lock and without a "
                             "render-time variable")
PY
}

report(){ # report <dir> <label>
  local out; out="$(scan "$1")"
  if [ -z "$out" ]; then
    no "$2: checker produced no verdicts (fail closed)"
    return
  fi
  while IFS=$'\t' read -r verdict subj detail; do
    [ -n "${verdict:-}" ] || continue
    case "$verdict" in
      OK)   echo "  ok: $subj — $detail" ;;
      FAIL) echo "  FAIL: $subj — $detail"; fail=1 ;;
      *)    echo "  FAIL: $subj — unparsable checker verdict '$verdict'"; fail=1 ;;
    esac
  done <<< "$out"
}

echo "--- kickstart credential invariants: $KS_DIR"
report "$KS_DIR" "repo kickstarts"

# --- self-test: the checker must reject a bad kickstart and accept a good one ---
echo "--- self-test (can this check actually fail?)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/bad.ks" <<'EOF'
text
rootpw --lock
user --name=admin --groups=wheel --iscrypted --password=$6$abcdefghijklmnop$QRS1tuvwx2yz3456789abcdefghij12345678901234567890123456789012345
EOF
cat > "$tmp/good.ks" <<'EOF'
text
rootpw --lock
user --name=admin --groups=wheel
sshkey --username=admin "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPublicKeyMaterialGoesHere000000000000 cluster-admin 20261118"
EOF
bad_out="$(scan "$tmp" | grep -c '^FAIL' || true)"
if [ "${bad_out:-0}" -ge 3 ]; then
  ok "a planted credential is detected (${bad_out} verdicts raised on the bad file set)"
else
  no "checker raised ${bad_out:-0} FAIL verdicts on a planted crypt(3) hash + --iscrypted; expected >=3 -- this check cannot be trusted to catch what it exists for"
fi
# The good file must pass on its own, or the check is just always-red noise.
goodtmp="$(mktemp -d)"; trap 'rm -rf "$tmp" "$goodtmp"' EXIT
cp "$tmp/good.ks" "$goodtmp/"
good_bad="$(scan "$goodtmp" | grep -c '^FAIL' || true)"
if [ "${good_bad:-0}" -eq 0 ]; then
  ok "a key-only kickstart passes (no false positive)"
else
  no "checker rejected a compliant key-only kickstart (${good_bad} FAILs) -- fix the checker, not the kickstarts"
fi

echo "--- $([ "$fail" -eq 0 ] && echo 'no credential material in any kickstart, and every account it creates is reachable' || echo 'SEE FAILURES ABOVE')"
exit "$fail"
