#!/usr/bin/env bash
# test-prometheus-rules-load.sh -- every rules file Prometheus is told to load must load.
#
# Why this exists, measured rather than imagined: at 11:45 on 2026-11-16 a rule annotation I
# added read `sudo -u cert-expiry-probe ls {{ default('/etc/letsencrypt/live') }}`. That is Jinja,
# and rules files under files/ are delivered with `copy`, not `template`, so nothing ever rendered
# it. Prometheus does not skip a rule file it cannot parse and carry on with the rest --
# `Error loading rule file patterns from config` is fatal to startup:
#
#   level=ERROR msg="Error loading rule file patterns from config (--config.file=...)"
#     err='... "CertExpiryProbeBlind": annotation "description": template: __alert_CertExpiryProbeBlind:1:
#          function "default" not defined'
#   prometheus.service: Main process exited, code=exited, status=2/INVALIDARGUMENT
#   prometheus.service: Failed with result 'exit-code'.  (repeated to the restart cap: FAILED)
#
# One bad annotation in one file therefore takes the whole monitoring server down, on every host,
# and it says so only in a journal nobody is looking at. Unit-style YAML validity is not enough
# either: that same file parsed as YAML and would pass any test that only loads it.
#
# So this checks three things the existing tests do not: that the annotations contain only
# expressions Prometheus' own templating defines (its `$labels`/`$value` set, never an Ansible
# variable or a Jinja filter); that every file the role installs is in `rule_files`, because an
# installed-but-unlisted rules file alerts as nothing; and, when promtool is on PATH, that
# promtool agrees -- the same check the server performs, so the gate and the failure are the same
# judgement rather than my approximation of it.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROLES="$ROOT/ansible/roles/monitoring"
CFG="$ROLES/templates/prometheus.yml.j2"
TASKS="$ROLES/tasks/prometheus.yml"
fail=0
pass(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

python3 - "$CFG" "$TASKS" "$ROLES" <<'PY'
import os, re, shutil, subprocess, sys, yaml

cfg_path, tasks_path, roles_dir = sys.argv[1:4]
failures = []
def ok(msg):  print("  ok: %s" % msg)
def bad(msg): print("  FAIL: %s" % msg); failures.append(msg)

cfg = open(cfg_path).read()
tasks = open(tasks_path).read()

# --- the rule_files list, read as the server reads it -------------------------
# The list has comments between entries, which is why this walks lines instead of matching one
# contiguous block: a regex that stops at the first comment reports one rule file and quietly
# passes every file below it.
lines = cfg.splitlines()
listed = []
conditional_entries = []
try:
    start = next(i for i, ln in enumerate(lines) if re.match(r"^rule_files:\s*$", ln))
except StopIteration:
    bad("prometheus.yml.j2 has no rule_files list -- nothing would be alerted on")
    start = len(lines)
conditional = False
for ln in lines[start + 1:]:
    if re.match(r"^\s*#", ln) or not ln.strip():
        continue
    # The list is Jinja: `- /etc/prometheus/mcp-alerts.yml` sits inside an
    # `{% if mcp_job_enabled %}`, so a `{%` line is still inside the list. Stopping at it made the
    # harness report a conditionally-loaded file as unlisted and invent a defect.
    if ln.startswith("{%"):
        conditional = ln.startswith("{% if")
        continue
    m = re.match(r"^\s+-\s*(\S+)\s*$", ln)
    if not m:
        break
    listed.append(m.group(1))
    if conditional:
        conditional_entries.append(m.group(1))
if listed:
    ok("rule_files lists %d file(s)%s" % (len(listed),
       " (%s behind a conditional)" % ", ".join(os.path.basename(p) for p in conditional_entries)
       if conditional_entries else ""))

# --- what the role actually installs ------------------------------------------
installed = dict(re.findall(r"src:\s*(\S+)\s*\n\s*dest:\s*(/etc/prometheus/\S+)", tasks))
if not installed:
    bad("tasks/prometheus.yml installs no rules files")

for dest in listed:
    name = os.path.basename(dest)
    if name not in installed and not os.path.exists(os.path.join(roles_dir, "files", name)):
        bad("rule_files lists %s, which nothing installs: Prometheus fails to start on a "
            "rule_files entry that is not on disk" % dest)
for src, dest in installed.items():
    if src.endswith(".j2"):
        continue                      # the config itself, not a rules file
    if dest not in listed:
        bad("%s is installed to %s but not listed in rule_files, so its alerts are invisible" % (src, dest))
if installed and not failures:
    ok("every installed rules file is loaded, and every loaded file has a source")

# --- Prometheus' own template expressions -------------------------------------
# The set PromQL defines for annotations, from the source's Template functions. Anything outside
# it -- an Ansible variable name, a Jinja filter like `default`, a path spliced in by hand --
# resolves at rule-load time to "function not defined", which aborts startup.
PROM_TEMPLATE = re.compile(
    r"""^\s*(?:
        \$[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)?(?:\[[^\]]*\])?   # $labels.x, $value, $labels["x"]
      | (?:title|toUpper|toLower|trim|trunc|reReplaceAll|safeQuery|query|first|label
        |humanize|humanizeDuration|humanizePercentage|humanizeTimestamp|pathPrefix
        |args|externalURL|tmpl|sf)\b[^}]*            # a function Prometheus knows
      )\s*$""",
    re.X,
)

def check_exprs(path, label):
    text = open(path).read()
    bad_exprs = []
    for expr in re.findall(r"\{\{(.*?)\}\}", text, re.S):
        if not PROM_TEMPLATE.match(expr.strip()):
            bad_exprs.append(expr.strip())
    if bad_exprs:
        bad("%s has template expressions Prometheus does not define: %s -- this is a startup "
            "failure, not a skipped rule" % (label, ", ".join("{{ %s }}" % e for e in bad_exprs[:3])))
        return False
    if re.search(r"\{\{[^}]*\{\{", text):
        bad("%s has nested template braces, which never render" % label)
        return False
    return True

checked = 0
for src, dest in sorted(installed.items()):
    if src.endswith(".j2"):
        continue
    path = os.path.join(roles_dir, "files", src)
    if not os.path.exists(path):
        bad("tasks/prometheus.yml installs %s, which is not in files/" % src)
        continue
    checked += 1
    try:
        doc = yaml.safe_load(open(path))
    except yaml.YAMLError as exc:
        bad("%s is not valid YAML: %s" % (src, exc))
        continue
    if not isinstance(doc, dict) or "groups" not in doc:
        bad("%s has no `groups:` key -- promtool would refuse it" % src)
        continue
    n_alerts = 0
    for group in doc["groups"]:
        if not group.get("name"):
            bad("%s has a group with no name" % src)
        for rule in group.get("rules", []):
            if "alert" not in rule and "record" not in rule:
                bad("%s has a rule with neither alert: nor record: %r" % (src, rule))
                continue
            if not rule.get("expr"):
                bad("%s: %s has no expr" % (src, rule.get("alert") or rule.get("record")))
            if "alert" in rule:
                n_alerts += 1
                sev = (rule.get("labels") or {}).get("severity")
                if sev not in ("critical", "warning", "info"):
                    bad("%s: %s has severity %r -- routing and dashboards key off this label"
                        % (src, rule["alert"], sev))
                if not (rule.get("annotations") or {}).get("summary"):
                    bad("%s: %s has no summary, so the alert carries no instruction" % (src, rule["alert"]))
                # `for:` must be a duration Prometheus parses, or the rule never fires.
                dur = rule.get("for")
                if dur is not None and not re.match(r"^\d+(ms|s|m|h|d)?$", str(dur)):
                    bad("%s: %s has `for: %r`, which is not a duration" % (src, rule["alert"], dur))
    if check_exprs(path, src):
        ok("%s: %d group(s), %d alert(s), annotations use only Prometheus template expressions"
           % (src, len(doc["groups"]), n_alerts))

# --- the detector itself, against the bug that motivated this file ------------
# A gate nobody has seen fail is a rumour. Re-introduce the exact defect in a scratch copy and
# require the check to reject it, so the check cannot rot into decoration.
poisonable = None
for src in sorted(installed):
    if src.endswith(".j2"):
        continue
    path = os.path.join(roles_dir, "files", src)
    if os.path.exists(path) and "{{ $labels." in open(path).read():
        poisonable = (src, path)
        break
if poisonable:
    text = open(poisonable[1]).read()
    poisoned = re.sub(r"\{\{ \$labels\.[a-z_]+ \}\}", "{{ default('/etc/letsencrypt/live') }}", text, count=1)
    if poisoned == text:
        bad("no {{ $labels.instance }} anywhere to poison -- the detector self-test has no subject")
    else:
        hits = [e.strip() for e in re.findall(r"\{\{(.*?)\}\}", poisoned, re.S)
                if not PROM_TEMPLATE.match(e.strip())]
        if hits:
            ok("the detector rejects `{{ default(...) }}`, the defect that took Prometheus down")
        else:
            bad("the detector ACCEPTED `{{ default(...) }}` -- it would not have caught the outage")

# --- promtool, when it exists --------------------------------------------------
promtool = shutil.which("promtool")
if not promtool:
    print("  note: promtool not on PATH, the server-side check leg was skipped "
          "(it is installed with prometheus; run this on the head to exercise it)")
else:
    for src in sorted(installed):
        if src.endswith(".j2"):
            continue
        path = os.path.join(roles_dir, "files", src)
        if not os.path.exists(path):
            continue
        proc = subprocess.run([promtool, "check", "rules", path], capture_output=True, text=True)
        if proc.returncode != 0:
            bad("promtool rejects %s: %s" % (src, (proc.stdout + proc.stderr).strip()[:400]))
        else:
            ok("promtool accepts %s" % src)

sys.exit(1 if failures else 0)
PY
rc=$?
[ "$rc" = 0 ] || fail=1
[ "$fail" = 0 ] && echo "PASS: prometheus rules load" || { echo "FAILURES: prometheus rules load"; exit 1; }
