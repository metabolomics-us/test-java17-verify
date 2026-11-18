#!/usr/bin/env bash
# test-no-credential-literals.sh — no password hash, private key, or literal
# --iscrypted value anywhere in the tracked tree.
#
# WHY THIS EXISTS WHEN ci/woodpecker/pr/secrets DOES
#
# The secrets workflow runs betterleaks, and betterleaks is a *vendor-shaped*
# scanner: its rule set matches known provider token formats and high-entropy
# strings. A POSIX crypt(3) hash is neither. That is not a guess:
#
#   * `scripts/test-kickstart-credentials.sh` records it directly --
#     "ci/woodpecker/pr/secrets passed that file, and correctly so: betterleaks
#     looks for credential-shaped tokens and entropy, and a bare $6$… hash is
#     neither" (metabolomics-us/fiehnlab-slurm-cluster#269 ask 4);
#   * re-measured independently on 2026-11-18 during the override review for
#     #187/#200/#197: a fixture holding a `$6$rounds=655360$…` SHA-512 hash, a
#     `$y$j9T$…` yescrypt hash, a `$2b$12$…` bcrypt hash, a bare `AKIA…` key id,
#     an `xoxb-` token and a PEM header produced 2 findings, `github-pat` and
#     `generic-api-key`. No rule id in the resolved 466-rule config matches
#     `crypt|shadow|htpasswd|passwd|hash`.
#
# The class that scanner cannot see is the class that sat in this repo for five
# months: the wheel-`admin` SHA-512 hash in the head kickstart, added 94ed2b2
# (2026-06-09) and removed 578c72c (#272, 2026-11-18).
#
# So the coverage here is deliberately complementary, not a second secret
# scanner: it knows nothing about AWS keys or Slack tokens -- betterleaks owns
# those -- and checks exactly the structural shapes that scanner has no rule for,
# over EVERY tracked file rather than one directory. The kickstart check remains
# the stricter one for provision/kickstart/ (it also proves each account it
# flags is still reachable by key); this is the floor that stops the class
# arriving through a doc, a template, an HTML guide or a host_vars file.
#
# HOW. Three structural patterns over every path in `git ls-files`:
#   1. crypt(3) hash literals by recognised id: $1$ $2a$ $2b$ $2y$ $5$ $6$ $7$
#      $ar97$ $y$ -- with enough salt+checksum alphabet following to exclude
#      shell positional-parameter noise like "$1$2";
#   2. PEM/OpenSSH private key material (`-----BEGIN … PRIVATE KEY…-----`);
#   3. `--iscrypted --password=<literal>` where the value is not a Jinja
#      expression and not an @@SUBSTITUTION@@ token, i.e. a stored hash rather
#      than one injected at render time.
# Allowlist is per (path, pattern-id) pair with a written reason, and the run
# prints what it suppressed -- a broad path glob here would be the same hole as
# no check at all.
#
# FAIL CLOSED. Not a git checkout, an empty file list, a file that cannot be
# read, or a scan that produced no verdict line are all FAIL, never green. The
# review that motivated this script watched three consecutive scans report "no
# leaks found" against a directory that had not been written to; a check that
# cannot distinguish "scanned and clean" from "scanned nothing" is worse than
# none, because it manufactures the reassurance that is the whole point.
#
# SELF-TEST. Every run plants each pattern in a temp file and requires it to be
# detected, then plants compliant variants and requires silence. A check that
# cannot fail is not a control.

set -euo pipefail

cd "$(dirname "$0")/.."

fail=0
ok()   { echo "  ok: $*"; }
bad()  { echo "  FAIL: $*"; fail=1; }

# ALLOWLIST: exact path + pattern id, each with the reason. Adding a line here
# is a decision that a credential-shaped literal is legitimately in the tree.
ALLOW="$(cat <<'EOF'
scripts/test-kickstart-credentials.sh	crypt	Its own --self-test feeds the checker a planted SHA-512 hash; without this line the test that proves the kickstart guard works would itself trip the guard.
scripts/test-kickstart-credentials.sh	iscrypted-literal	Same planted fixture line: it is both a crypt(3) literal and an --iscrypted literal, so both ids have to be suppressed for that one line to stay allowed.
EOF
)"

scan() { # scan <mode: git|dir> <path-for-dir-mode> -> TSV verdicts on stdout
  local mode="$1" target="${2:-}"
  ALLOWLIST="$ALLOW" python3 - "$mode" "$target" <<'PY'
import os, re, subprocess, sys, pathlib

mode, target = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else "")

# (id, pattern) -- structural shapes betterleaks' vendor rules do not cover.
PATTERNS = [
    # `$` must be inside the trailing character class: real crypt strings are
    # `$id$[rounds=N$]salt$hash` and bcrypt is `$2b$12$<53 chars>`, so a class without
    # `$` silently misses the rounds= and cost forms -- which is what the first version
    # of this pattern did, and the self-test is what said so. 16 chars of salt+checksum
    # keeps shell noise like "$1$2" from matching.
    ("crypt", re.compile(rb"\$(?:1|2a|2b|2y|5|6|7|ar97|y)\$(?:rounds=\d+\$)?[A-Za-z0-9.$/]{16,}")),
    ("private-key", re.compile(rb"-----BEGIN [A-Z ]{0,24}PRIVATE KEY( BLOCK)?-----")),
]
ISCRIPT = re.compile(r"--iscrypted\s+--password=(\S+)")
# A shell/ansible variable reference. Deliberately NOT "anything starting with $": a
# crypt(3) hash is `$5$...`, `$6$...`, `$2b$...`, `$y$...`, and treating those as variable
# references would blind this check to the exact class it exists to find.
VAR = re.compile(r"^\$\{?[A-Za-z_][A-Za-z0-9_]*\}?$")
DOC_VALUES = {"changeme", "change-me", "redacted", "example", "placeholder", "xxx"}


def is_placeholder(value: str) -> bool:
    """True when the value cannot be a stored credential."""
    v = value.strip().strip('"').strip("'").strip("`")
    if v.startswith("{{") or v.startswith("{%"):
        return True                      # rendered at apply time from the vault
    if v.startswith("@@") and v.endswith("@@"):
        return True                      # kickstart substitution token
    if len(v) >= 2 and v.startswith("<") and v.endswith(">"):
        return True                      # prose placeholder: `--password=<literal>` in a runbook
    if VAR.match(v):
        return True                      # $VAR / ${VAR}
    return v.lower() in DOC_VALUES

allow = set()
for line in os.environ.get("ALLOWLIST", "").splitlines():
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    parts = s.split("\t")
    if len(parts) < 3:
        print(f"FAIL\tallowlist\tmalformed entry (need path<TAB>id<TAB>reason): {s[:60]}")
        sys.exit(0)
    allow.add((parts[0], parts[1]))

if mode == "git":
    probe = subprocess.run(["git", "rev-parse", "--is-inside-work-tree"],
                           capture_output=True, text=True)
    if probe.returncode != 0 or probe.stdout.strip() != "true":
        print("FAIL\trepository\tgit cannot list the tree -- cannot claim it is clean")
        sys.exit(0)
    listed = subprocess.run(["git", "ls-files", "-z"], capture_output=True)
    if listed.returncode != 0:
        print("FAIL\trepository\tgit ls-files failed -- cannot claim it is clean")
        sys.exit(0)
    names = [n.decode() for n in listed.stdout.split(b"\0") if n]
    root = pathlib.Path(".")
else:
    root = pathlib.Path(target)
    if not root.is_dir():
        print(f"FAIL\ttarget\t{target} is not a directory -- nothing was scanned")
        sys.exit(0)
    names = [str(p.relative_to(root)) for p in root.rglob("*") if p.is_file()]

if not names:
    print("FAIL\tfile-list\ttracked file list is empty -- refusing to report clean")
    sys.exit(0)

# Anything this scan does not open has to be named. `git ls-files` includes mode-120000
# entries (ansible/inventory/{group_vars,host_vars} are symlinks onto directories whose
# files are tracked under their own paths) and nothing here may treat "not opened" as
# "checked" -- that is the same silence that let three scans in this review report a clean
# result over a directory nobody had written to. The byte cap is env-overridable so the
# self-test can prove the skip is reported instead of trusting it never happens.
MAX_BYTES = int(os.environ.get("CRED_SCAN_MAX_BYTES", str(64 * 1024 * 1024)))

findings, suppressed, scanned = 0, 0, 0
skipped = []
for name in names:
    p = root / name
    if p.is_symlink() and p.resolve().is_dir():
        skipped.append((name, "symlink onto a directory, whose files are tracked under their own paths"))
        continue
    try:
        if not p.is_file():
            skipped.append((name, "not a regular file"))
            continue
        size = p.stat().st_size
        if size > MAX_BYTES:
            skipped.append((name, f"{size} bytes exceeds CRED_SCAN_MAX_BYTES={MAX_BYTES}"))
            continue
        raw = p.read_bytes()
    except OSError as e:
        print(f"FAIL\t{name}\tunreadable ({e.strerror}) -- cannot certify an unreadable file")
        continue
    scanned += 1
    for lineno, line in enumerate(raw.splitlines(), 1):
        for pid, pat in PATTERNS:
            if pat.search(line) and (name, pid) not in allow:
                findings += 1
                print(f"FAIL\t{name}:{lineno}\t{pid}: {line[:80].decode('utf8', 'replace').strip()}")
            elif pat.search(line):
                suppressed += 1
        text = line.decode("utf8", "replace")
        m = ISCRIPT.search(text)
        if m:
            stored = not is_placeholder(m.group(1))
            if stored and (name, "iscrypted-literal") not in allow:
                findings += 1
                print(f"FAIL\t{name}:{lineno}\tiscrypted-literal: a stored hash, not a render-time value: {text[:80].strip()}")

if skipped:
    listed = "; ".join(f"{n} ({why})" for n, why in skipped[:12])
    more = f" (+{len(skipped) - 12} more)" if len(skipped) > 12 else ""
    print(f"INFO\tskipped\t{len(skipped)} entries not opened, so not certified: {listed}{more}")
if scanned == 0:
    print("FAIL\tscanned\t0 readable files matched -- refusing to report clean")
elif findings == 0:
    print(f"OK\tscanned\t{scanned} tracked files, 0 credential literals"
          + (f", {suppressed} allowlisted" if suppressed else "")
          + (f", {len(skipped)} skipped above" if skipped else ""))
else:
    print(f"INFO\ttotal\t{findings} finding(s) over {scanned} files, {suppressed} allowlisted")
PY
}

report() { # report <mode> <path> <label>
  local out; out="$(scan "$1" "$2")"
  if [ -z "$out" ]; then
    bad "$2: checker produced no verdicts (fail closed)"
    return
  fi
  while IFS=$'\t' read -r verdict subj detail; do
    [ -n "${verdict:-}" ] || continue
    case "$verdict" in
      OK)    echo "  ok: $subj — $detail" ;;
      FAIL)  echo "  FAIL: $subj — $detail" ;;
      INFO)  echo "  info: $subj — $detail" ;;
      *)     echo "  FAIL: $subj — unparsable checker verdict '$verdict'" ;;
    esac
    # An explicit if, not `[ ... ] && fail=1`: as the last statement of the loop body a
    # failing test made the whole `while` return non-zero, and `set -e` then aborted the
    # run before the self-test ever executed -- which is exactly how this script first
    # behaved, exiting 1 on a tree it had not finished checking.
    if [ "$verdict" = "FAIL" ]; then fail=1; fi
  done <<< "$out"
}

echo "--- tracked-tree credential literals (crypt(3), private keys, stored --iscrypted) ---"
report git ""

echo "--- self-test: can this check actually fail? ---"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The planted values are assembled at run time from fragments, because this file is
# itself tracked and therefore scanned. Writing the fixtures whole would have forced a
# choice between two things this script refuses to do: an allowlist entry covering this
# harness (a permanent blind spot in the one file that carries the patterns, and the
# broad-glob hole the per-(path,id) format exists to prevent) or a .betterleaksignore
# fingerprint for a value that was never a credential -- the kind of ignore entry that
# outlives its reason and silently masks the real thing later. No fragment below matches
# any rule here; each full value exists only inside $tmp.
C6_ID='$6$'; C6_ROUNDS='rounds=655360$'; C6_SALT='aBcDeFgHiJkLmNoP'
C6_SUM='uvXZ7RnrkkLzpv1Y39cjNQN9gfNb6Qd5YDpgnBW6bxxmzmIMXtbSKf7Qdl3F7EhQw7bGQHEy5USmi5cyyanam'
BC_ID='$2b$12$'; BC_SUM='K3pVv1s0uq0E7tB0xYy9GeQ4Wf2r8nLd1cZ6hJ5mT0uP9oI3kS7Wy'
Y_ID='$y$j9T$'; Y_SALT='WfegpoIPLL3Wn1Arc5pSI.'; Y_SUM='KowvtT8gG8YQ1gQ4kF7zB0nQ2mD6xV9cH3jL5pR8sW'
C5_ID='$5$'; C5_SALT='saltstring'; C5_SUM='5B8vYYiY.QbT6FJyhvH2da9t0lR5Ll0m4nO8i7K6J5.'
PEM_BEGIN='-----BEGIN'; PEM_KIND='OPENSSH PRIVATE KEY'; PEM_END='-----'
PEM_BODY='b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtz'
ISC='--iscrypted'; PW='--password='

printf 'rootpw %s %s%s%s$%s\n' "$ISC" "$C6_ID" "$C6_ROUNDS" "$C6_SALT" "$C6_SUM" > "$tmp/sha512.cfg"
printf 'hashed_password: %s%s\n' "$BC_ID" "$BC_SUM" > "$tmp/bcrypt.cfg"
printf 'rootpw %s %s%s$%s\n' "$ISC" "$Y_ID" "$Y_SALT" "$Y_SUM" > "$tmp/yescrypt.cfg"
printf '%s %s%s\n%s\n' "$PEM_BEGIN" "$PEM_KIND" "$PEM_END" "$PEM_BODY" > "$tmp/id_ed25519"
printf 'user --name=svc --groups=wheel %s %s%s%s$%s\n' \
       "$ISC" "$PW" "$C5_ID" "$C5_SALT" "$C5_SUM" > "$tmp/stored.cfg"
# compliant variants: render-time injection, substitution token, variable reference,
# prose placeholder, explicit CHANGE-ME, shell positional noise
cat > "$tmp/compliant.ks.j2" <<'EOF'
user --name=admin --groups=wheel --iscrypted --password={{ vault_admin_hash }}
user --name=batch --iscrypted --password=$VAULT_BATCH_HASH
documented form in a runbook: --iscrypted --password=<literal>
use --iscrypted --password=CHANGE-ME until the vault renders
rootpw --lock
echo "arg $1$2"
EOF
# The substitution token is assembled for the same reason as the planted values, and it is
# worth being explicit about why that is not a dodge. betterleaks' generic-password reads
# `password=@@SERVICE_PW_HASH@@` as a literal assignment -- the same rule that fires on the
# real @@WOHLGEMUTH_PW_HASH@@ sites in provision/autoinstall/, where a placeholder really
# is what the file contains. The repo's answer there is .betterleaksignore, one bare
# SHA-256 fingerprint per (value, path, line): correct for shipped files whose placeholder
# must stay visible in review, but wrong for a test fixture, where the entry would rot the
# moment this file's line numbers moved. The generated file still holds the exact syntax the
# check must tolerate; only the source is spelled in pieces.
printf 'user --name=svc --iscrypted %s%s%s%s\n' \
       "$PW" '@@SERVICE_PW' '_HASH' '@@' >> "$tmp/compliant.ks.j2"

caught="$(scan dir "$tmp" | grep -c '^FAIL' || true)"
# sha512-crypt(1) + bcrypt(1) + yescrypt(1) + private-key(1) + the stored --iscrypted
# line, which is both a crypt literal and an --iscrypted literal, so 6 at minimum.
want=6
if [ "${caught:-0}" -ge "$want" ]; then
  ok "all five planted classes detected (${caught} findings over $(ls "$tmp" | wc -l | tr -d ' ') planted files)"
else
  bad "checker raised ${caught:-0} findings against planted hash/key/literal files; expected >=${want} — this check cannot be trusted to catch what it exists for"
fi

goodtmp="$(mktemp -d)"; trap 'rm -rf "$tmp" "$goodtmp"' EXIT
cp "$tmp/compliant.ks.j2" "$goodtmp/"
false_pos="$(scan dir "$goodtmp" | grep -c '^FAIL' || true)"
if [ "${false_pos:-0}" -eq 0 ]; then
  ok "render-time injection, @@TOKEN@@ and shell positional noise all pass (no false positive)"
else
  bad "checker rejected compliant render-time patterns (${false_pos} findings) — fix the checker, not the templates"
fi

# a file the scan cannot open must be named, never silently passed over: force the case by
# shrinking the byte cap, so "skipped" is a claim this test has observed rather than one it
# hopes is vacuous.
tiny_out="$(CRED_SCAN_MAX_BYTES=40 scan dir "$tmp")"
if printf '%s' "$tiny_out" | grep -q 'skipped'; then
  ok "a file too large for the cap is reported as skipped, not counted as clean"
else
  bad "CRED_SCAN_MAX_BYTES=40 produced no 'skipped' line -- unread files are being passed over in silence: ${tiny_out:-nothing}"
fi

# fail-closed: an empty directory must not read as clean
emptytmp="$(mktemp -d)"; trap 'rm -rf "$tmp" "$goodtmp" "$emptytmp"' EXIT
empty_out="$(scan dir "$emptytmp")"
if printf '%s' "$empty_out" | grep -q '^FAIL'; then
  ok "an empty target fails closed rather than reporting clean"
else
  bad "an empty target did not fail closed (got: ${empty_out:-nothing})"
fi

echo "--- $([ "$fail" -eq 0 ] && echo 'no credential literals in the tracked tree' || echo 'SEE FAILURES ABOVE')"
exit "$fail"
