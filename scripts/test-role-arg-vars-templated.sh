#!/usr/bin/env bash
# test-role-arg-vars-templated.sh -- an identity argument is either literal or templated.
#
# Why this exists: `groups: ["{{ node_exporter_textfile_group }}", cert_expiry_probe_reader_group]`
# (roles/monitoring/tasks/cert_expiry_probe.yml, shipped in #226) reads as one templated item and
# one more item of the same kind. It is not: the second is a bare scalar, so Ansible passes the
# string "cert_expiry_probe_reader_group" as a group NAME. The head's converge died at
# `Certificate expiry probe user` with "Group cert_expiry_probe_reader_group does not exist", and
# because that task gates the unit and the timer, certificate-expiry monitoring was merged, wired
# into Prometheus, and installed on the host -- while never running. Nothing caught it:
# `--syntax-check` parses, ansible-lint lints, and neither evaluates an argument list, so a typo
# that is invisible to a reader and a type error to the module walks straight through both gates.
#
# The rule is narrow on purpose. Bare words are legal for identities (`group: wheel`), so the smell
# is specifically a bare word that is ALSO the name of a variable the repo defines -- there is no
# reason for a literal group called `cert_expiry_probe_reader_group` to exist, and every real case
# is a forgotten {{ }}. Identities were chosen over arguments in general because a wrong identity
# fails the way this one did: loudly on a fresh host, silently on a host where a same-named group
# happens to exist.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
fail=0
pass(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

out=$(python3 - "$ROOT" <<'PY'
import os, re, sys

root = sys.argv[1]
ag = os.path.join(root, "ansible")

# --- names the repo defines as variables (top-level keys only) ---------------
KEY = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*):")
def names_in(path):
    out = set()
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("#") or line[:1].isspace():
                    continue
                m = KEY.match(line)
                if m:
                    out.add(m.group(1))
    except OSError:
        pass
    return out

varnames = set()
for base in ("group_vars", "roles"):
    for dirpath, _dirs, files in os.walk(os.path.join(ag, base)):
        for fn in files:
            if not fn.endswith(".yml"):
                continue
            rel = os.path.relpath(os.path.join(dirpath, fn), os.path.join(ag, base))
            top = rel.split(os.sep)[0]
            if base == "group_vars" or top in ("defaults", "vars"):
                varnames |= names_in(os.path.join(dirpath, fn))

# --- identity arguments to scan ----------------------------------------------
ID_KEYS = ("groups", "owner", "group", "user", "home", "shell")
KEYLINE = re.compile(r"^(\s*)(?:(?:ansible\.builtin|community\.general)\.)?[a-z_]+:\s*")
IDLINE = re.compile(r"^(\s*)(" + "|".join(ID_KEYS) + r"):\s*(.*?)\s*$")
ITEM = re.compile(r"^(\s*)-\s*(.*?)\s*$")

def strip_comment(value):
    quote = None
    for i, ch in enumerate(value):
        if quote:
            if ch == quote:
                quote = None
        elif ch in "\"'":
            quote = ch
        elif ch == "#" and (i == 0 or value[i - 1] in " \t"):
            return value[:i]
    return value

def tokens(value):
    """Bare identity words in an inline scalar or flow list; templated parts removed."""
    value = re.sub(r"\{%.*?%\}", "", value)
    value = re.sub(r"\{\{.*?\}\}", "", value)
    value = value.strip()
    if value.startswith("[") and value.endswith("]"):
        value = value[1:-1]
    hits = []
    for part in value.split(","):
        part = part.strip()
        if not part:
            continue
        quoted = part[0] in "\"'" and part[-1] == part[0] and len(part) > 1
        word = part.strip("\"'").strip()
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", word) and word in varnames:
            hits.append((word, "quoted" if quoted else "bare"))
    return hits

targets = []
for base in ("roles", "playbooks"):
    start = os.path.join(ag, base)
    for dirpath, _dirs, files in os.walk(start):
        for fn in files:
            if fn.endswith(".yml") and ("tasks" in dirpath or base == "playbooks"):
                targets.append(os.path.join(dirpath, fn))
targets.append(os.path.join(ag, "site.yml"))

problems = []
for path in sorted(set(targets)):
    with open(path, encoding="utf-8") as fh:
        lines = fh.read().splitlines()
    block_indent = None      # indent of items under a `groups:`-style key with no inline value
    key = None
    for no, raw in enumerate(lines, 1):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        m = IDLINE.match(raw)
        if m and not m.group(0).lstrip().startswith("- "):
            key, block_indent = m.group(2), None
            inline = strip_comment(m.group(3))
            if inline:
                for word, kind in tokens(inline):
                    problems.append((path, no, key, word, kind))
            else:
                block_indent = None
            continue
        if key:
            it = ITEM.match(raw)
            if it:
                word_indent = len(it.group(1))
                if block_indent is None:
                    block_indent = word_indent
                if word_indent >= block_indent:
                    for word, kind in tokens(strip_comment(it.group(2))):
                        problems.append((path, no, key, word, kind))
                    continue
            key, block_indent = None, None
        if re.match(r"^\s*[A-Za-z_.][A-Za-z0-9_.]*:", raw):
            key, block_indent = None, None

for path, no, key, word, kind in problems:
    print("%s:%d: %s: passes the VARIABLE NAME %r to %s as a literal string (%s) -- wrap it in {{ }}"
          % (os.path.relpath(path, root), no, key, word, "identity argument", kind))
sys.exit(1 if problems else 0)
PY
)
rc=$?

if [ "$rc" -eq 0 ]; then
  pass "no identity argument hands a variable name to a module as a literal"
else
  echo "$out"
  bad "identity argument(s) above pass a variable NAME instead of its value"
fi

# The regression that motivated this gate must stay fixed and stay detected.
CERT="$ROOT/ansible/roles/monitoring/tasks/cert_expiry_probe.yml"
if [ -r "$CERT" ]; then
  if grep -q 'groups:.*{{ cert_expiry_probe_reader_group }}' "$CERT"; then
    pass "the certbot lineage group is templated, not named"
  else
    bad "cert_expiry_probe.yml: the reader group must be {{ cert_expiry_probe_reader_group }}"
  fi
  # Second, sharper question: on the `groups:` lines themselves, is every occurrence of the name
  # inside {{ }}? Scoped to those lines because the file also mentions the variable in prose (the
  # fail message tells an operator to set it), and a whole-file scan would flag that as a bug.
  # Exit codes are explicit -- 0 clean, 1 violation, anything else is the checker breaking, which
  # must never fall through as a pass.
  python3 - "$CERT" <<'PYCHK'
import re, sys
bad = []
for no, line in enumerate(open(sys.argv[1]), 1):
    if not re.match(r"^\s*groups:", line):
        continue
    if "cert_expiry_probe_reader_group" in re.sub(r"\{\{.*?\}\}", "", line):
        bad.append(no)
if bad:
    print("bare reader-group name on groups: line(s) %s" % bad)
    sys.exit(1)
sys.exit(0)
PYCHK
  case $? in
    0) pass "every reader-group use on a groups: line is templated" ;;
    1) bad "cert_expiry_probe.yml passes the reader group as a bare word (see line above)" ;;
    *) bad "the templating checker itself failed -- a broken check must not read as clean" ;;
  esac
fi

# A scanner that scans nothing is a green light for free.
checked=$(find "$ROOT/ansible/roles" -path "*/tasks/*.yml" | wc -l | tr -d ' ')
if [ "${checked:-0}" -ge 20 ]; then
  pass "scanner covers $checked role task files"
else
  bad "scanner only covers ${checked:-0} task files -- the gate would miss more than it checks"
fi

[ "$fail" -eq 0 ] && echo "ALL PASS" || exit 1
