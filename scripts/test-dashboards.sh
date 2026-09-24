#!/usr/bin/env bash
# Offline checks on the provisioned Grafana dashboards.
#
# The monitoring role copies files/dashboards/ wholesale into
# /var/lib/grafana/dashboards, and Grafana loads each file on its own. A file
# that is malformed, or whose uid collides with another, is skipped with a line
# in Grafana's own log and NOTHING ELSE: the dashboard simply is not there. A
# converge reports ok, the playbook reports changed, and the only way to find
# out is for somebody to go looking for a dashboard they expected.
#
# So this gate proves the things that fail that quietly:
#
#   1. every dashboard parses as JSON;
#   2. uid and title are present and unique across the whole tree (a duplicate
#      uid means the second file silently loses);
#   3. every panel target carries an expr, and every $variable it references is
#      declared in that dashboard's templating list -- a dashboard querying
#      $instance without an instance variable renders empty forever and looks
#      like a broken exporter;
#   4. braces and parentheses balance in every expr.
#
# What it deliberately does NOT do is check that the metrics exist: that needs
# a live Prometheus, which CI has no business reaching. Ask the server instead,
# from the head:
#
#   curl -sS -o /dev/null -w '%{http_code}\n' --get \
#     http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=<expr>'
#
# 400 is a parse error with the position; 200 with an empty result is a query
# that is fine and matches nothing yet.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

pass=0
fail=0
check() { # name rc
  if [ "$2" = 0 ]; then pass=$((pass + 1)); echo "ok:   $1"
  else fail=$((fail + 1)); echo "FAIL: $1"; fi
}

DASH=ansible/roles/monitoring/files/dashboards

# A tree with no dashboards in it would pass every check below without
# checking anything, which reads exactly like a green run.
n=$(find "$DASH" -name '*.json' -type f | wc -l)
if [ "$n" -lt 5 ]; then
  echo "FAIL: only $n dashboards found under $DASH -- this gate checked nothing"
  exit 1
fi
echo "ok:   found $n dashboards"

python3 - "$DASH" <<'PYEOF'
import json, os, re, sys

root = sys.argv[1]
problems = []
uids, titles = {}, {}

# $__rate_interval and friends are Grafana's own; a bare number is a
# label_replace capture group ("$1"), not a dashboard variable.
BUILTIN = {
    "__rate_interval", "__interval", "__interval_ms", "__range", "__range_s",
    "__range_ms", "__from", "__to", "__name__", "__dashboard", "__user",
    "__org", "timeFilter", "timeGroup",
}

def targets(panel):
    yield from panel.get("targets", [])
    for sub in panel.get("panels", []):
        yield from targets(sub)

def balanced(expr):
    pairs = {")": "(", "}": "{", "]": "["}
    stack = []
    in_str = None
    prev = ""
    for ch in expr:
        if in_str:
            if ch == in_str and prev != "\\":
                in_str = None
        elif ch in "\"'`":
            in_str = ch
        elif ch in "({[":
            stack.append(ch)
        elif ch in pairs:
            if not stack or stack.pop() != pairs[ch]:
                return False
        prev = ch
    return not stack and in_str is None

for dirpath, _, names in os.walk(root):
    for name in sorted(names):
        if not name.endswith(".json"):
            continue
        path = os.path.join(dirpath, name)
        rel = os.path.relpath(path, root)
        try:
            with open(path) as fh:
                d = json.load(fh)
        except Exception as e:
            problems.append(f"{rel}: not valid JSON: {e}")
            continue

        uid = d.get("uid")
        title = d.get("title")
        if not uid:
            problems.append(f"{rel}: no uid; Grafana will mint one and the "
                            "dashboard's URL changes on every provision")
        elif uid in uids:
            problems.append(f"{rel}: uid {uid!r} already used by {uids[uid]}; "
                            "one of the two silently loses")
        else:
            uids[uid] = rel
        if not title:
            problems.append(f"{rel}: no title")
        elif title in titles:
            problems.append(f"{rel}: title {title!r} already used by "
                            f"{titles[title]}")
        else:
            titles[title] = rel

        declared = {v.get("name") for v in
                    d.get("templating", {}).get("list", [])}
        panels = d.get("panels", [])
        if not panels:
            problems.append(f"{rel}: no panels")
        ids = []
        for p in panels:
            if p.get("id") is not None:
                ids.append(p["id"])
            # A row is a divider and a text panel is documentation; both
            # legitimately query nothing. Every LLM dashboard here opens with a
            # text panel telling the reader what to look at first, so demanding
            # a target of every panel would fail on content that works.
            if p.get("type") in ("row", "text", "dashlist", "news"):
                continue
            exprs = [t.get("expr") for t in targets(p)]
            if not exprs:
                problems.append(f"{rel}: panel {p.get('title')!r} is a "
                                f"{p.get('type')!r} with no targets, so it can "
                                "only ever render empty")
            for expr in exprs:
                where = f"{rel}: panel {p.get('title')!r}"
                if not expr:
                    problems.append(f"{where}: a target with no expr")
                    continue
                if not balanced(expr):
                    problems.append(f"{where}: unbalanced brackets in expr")
                for m in re.finditer(r"\$\{(\w+)[:}]|\$(\w+)", expr):
                    var = m.group(1) or m.group(2)
                    if var.isdigit() or var in BUILTIN:
                        continue
                    if var not in declared:
                        problems.append(
                            f"{where}: expr uses ${var} but the dashboard "
                            f"declares no such variable, so it renders empty")
        dupes = {i for i in ids if ids.count(i) > 1}
        if dupes:
            problems.append(f"{rel}: duplicate panel ids {sorted(dupes)}")

if problems:
    for p in problems:
        print("  " + p)
    sys.exit(1)
print(f"  {len(uids)} dashboards, uids and titles unique, "
      "every expr's variables declared")
PYEOF
check "dashboard structure, uids, titles and query variables" "$?"

printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
