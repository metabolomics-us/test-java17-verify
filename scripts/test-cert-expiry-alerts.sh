#!/usr/bin/env bash
# test-cert-expiry-alerts.sh -- the certificate monitoring cannot disagree with itself.
#
# Why this exists: the expiry thresholds live in three places that are edited at
# different times by different mechanisms -- the alert rules (static YAML, because
# Prometheus' `$labels` is not renderable by Jinja), group_vars (which the systemd
# unit passes to the probe as --warn-days/--crit-days), and the probe's argparse
# defaults (what `systemctl start cert-expiry-probe.service` prints). Drift between
# them produces an operator reading "ok" on the host while Prometheus pages, or the
# reverse: a certificate paging at 30 days because somebody moved a number in one
# file only.
#
# It also checks the wiring that a rename breaks silently: every metric the rules
# select must actually be emitted by the probe, the rules file must be listed in
# Prometheus' rule_files, and the task must install it to exactly that path. Those
# are the three ways "the monitoring was merged" can coexist with "the monitoring
# never runs".
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RULES="$ROOT/ansible/roles/monitoring/files/cert-expiry-alerts.yml"
GROUP_VARS="$ROOT/ansible/group_vars/all/main.yml"
PROM_CFG="$ROOT/ansible/roles/monitoring/templates/prometheus.yml.j2"
PROM_TASKS="$ROOT/ansible/roles/monitoring/tasks/prometheus.yml"
PROBE="$ROOT/ansible/roles/monitoring/files/cert-expiry-probe.py"
UNIT="$ROOT/ansible/roles/monitoring/tasks/cert_expiry_probe.yml"
fail=0
pass(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

[ -r "$RULES" ] || { bad "missing $RULES"; exit 1; }

python3 - "$RULES" "$GROUP_VARS" "$PROM_CFG" "$PROM_TASKS" "$PROBE" "$UNIT" <<'PY'
import contextlib
import importlib.util
import io
import os
import re
import shlex
import subprocess
import sys
import tempfile
import yaml

rules_path, group_vars_path, prom_cfg_path, prom_tasks_path, probe_path, unit_path = sys.argv[1:7]
# files/ -> monitoring/ -> roles/ -> ansible/ -> repo root
ROOT_DIR = os.path.abspath(os.path.join(os.path.dirname(rules_path), "..", "..", "..", ".."))
certbot_defaults_path = os.path.join(ROOT_DIR, "ansible/roles/certbot/defaults/main.yml")
failures = []
def ok(msg):
    print("  ok: %s" % msg)
def bad(msg):
    print("  FAIL: %s" % msg)
    failures.append(msg)

group_vars = open(group_vars_path).read()
probe = open(probe_path).read()
unit = open(unit_path).read()
prom_cfg = open(prom_cfg_path).read()
prom_tasks = open(prom_tasks_path).read()

def group_var(name):
    m = re.search(r'^%s:\s*(\S+)' % re.escape(name), group_vars, re.M)
    if not m:
        bad("group_vars defines no %s" % name)
        return None
    return m.group(1).strip('"')

warn = group_var('cert_expiry_warn_days')
crit = group_var('cert_expiry_crit_days')
live_dir = group_var('cert_expiry_probe_live_dir')
reader_group = group_var('cert_expiry_probe_reader_group')
interval = group_var('cert_expiry_probe_interval')

doc = yaml.safe_load(open(rules_path))
rules = {r['alert']: r for g in doc['groups'] for r in g['rules']}
ok("rules parse as YAML: %s" % ", ".join(sorted(rules)))

# --- 1. the numbers in the rules are the numbers in group_vars -----------------
def expr_number(alert, op, bound):
    expr = rules[alert]['expr']
    pattern = r'%s\s*%s\s*(\d+)' % ('cert_expiry_days', re.escape(op))
    m = re.search(pattern, expr)
    if not m:
        bad("%s expr has no `cert_expiry_days %s <number>`: %r" % (alert, op, expr))
        return None
    value = int(m.group(1))
    if value != int(bound):
        bad("%s uses %s but group_vars says %s" % (alert, value, bound))
    return value

if warn and crit:
    expr_number('CertExpirySoon', '<', warn)
    expr_number('CertExpiryCritical', '<', crit)
    ok("rule thresholds equal cert_expiry_warn_days=%s / cert_expiry_crit_days=%s" % (warn, crit))
    if float(warn) <= float(crit):
        bad("warn (%s) must exceed crit (%s) or one tier swallows the other" % (warn, crit))

# The probe's own defaults decide what an operator sees when they start the unit by
# hand, so they have to carry the same numbers.
for flag, bound, label in (('--warn-days', warn, 'warning'), ('--crit-days', crit, 'critical')):
    m = re.search(r'add_argument\("%s",.*?default=([\d.]+)' % re.escape(flag), probe, re.S)
    if not m:
        bad("probe has no %s default" % flag)
    elif bound is not None and float(m.group(1)) != float(bound):
        bad("probe %s default is %s, group_vars says %s" % (flag, m.group(1), bound))
if warn and crit:
    ok("probe --warn-days/--crit-days defaults match group_vars")

# --- 2. the tiers are disjoint, as the header of the rules file claims ---------
expired = rules['CertExpired']['expr']
if 'cert_expiry_days < 0' not in expired:
    bad("CertExpired does not select negative days: %r" % expired)
# Expired takes everything negative; Critical takes [0, crit); Soon takes [crit, warn).
crit_expr = rules['CertExpiryCritical']['expr']
soon_expr = rules['CertExpirySoon']['expr']
if not re.search(r'cert_expiry_days\s*>=\s*0\b', crit_expr):
    bad("CertExpiryCritical overlaps CertExpired -- it needs a `>= 0` lower bound: %r" % crit_expr)
if crit and not re.search(r'cert_expiry_days\s*>=\s*%s\b' % crit, soon_expr):
    bad("CertExpirySoon overlaps CertExpiryCritical -- it needs a `>= %s` lower bound: %r" % (crit, soon_expr))
if not failures:
    ok("expiry tiers are mutually exclusive, so one failing certificate is one alert")

# --- 3. every metric the rules select is a metric the probe emits --------------
selected = set()
for rule in rules.values():
    selected |= set(re.findall(r'\b(cert_[a-z_]+)\b', rule['expr']))
# A metric counts as emitted if the probe publishes it, judged by the two forms it
# can appear in there: a HELP line (every series the probe writes has one) or the
# metric name followed by its labels. Renaming on one side only shows up here.
missing = sorted(m for m in selected
                 if ('# HELP %s ' % m) not in probe and ('%s{' % m) not in probe)
if missing:
    bad("rules select metrics the probe never emits: %s" % ", ".join(missing))
else:
    ok("every metric in an expression is emitted by the probe (%s)" % ", ".join(sorted(selected)))

# --- 4. the rules are actually loaded -----------------------------------------
installed = re.findall(r'src:\s*(cert-expiry-alerts\.yml)\s*\n\s*dest:\s*(\S+)', prom_tasks)
if not installed:
    bad("tasks/prometheus.yml does not install cert-expiry-alerts.yml")
else:
    src, dest = installed[0]
    if dest not in prom_cfg:
        bad("%s is installed to %s which prometheus.yml.j2 does not list in rule_files" % (src, dest))
    else:
        ok("rules installed to %s and listed in rule_files" % dest)

# --- 5. every rule is actionable ----------------------------------------------
for name, rule in rules.items():
    sev = rule.get('labels', {}).get('severity')
    if sev not in ('critical', 'warning'):
        bad("%s has no usable severity: %r" % (name, rule.get('labels')))
    annotation = " ".join(str(v) for v in rule.get('annotations', {}).values())
    if len(annotation) < 40:
        bad("%s has no description an on-call operator can act on" % name)
    if live_dir and name in ('CertLineageMissing', 'CertUnreadable') and live_dir not in annotation:
        bad("%s does not name the directory to look in (%s)" % (name, live_dir))
ok("every rule has a severity and a description with the path to check")

# --- 6. the systemd unit is a command that actually parses ---------------------
# The unit is Jinja inside a YAML block scalar, and this repo has been bitten twice by
# rendering accidents: a Jinja block tag swallowing the newline that made the next unit
# directive an argument of ExecStart (fixed in b1406be), and a value that can render
# empty and then swallow the flag after it. Neither shows up until systemd runs the unit,
# and by then the symptom is "no certificate metrics". So render ExecStart here with this
# repo's real values and hand the tokens to the probe's own argument parser.
exec_match = re.search(r'^\s*ExecStart=/usr/bin/python3 (/usr/local/bin/\S+)(.*)$', unit, re.M)
if not exec_match:
    bad("no ExecStart running cert-expiry-probe.py in the unit")
else:
    script_path, tail = exec_match.groups()
    # The script it names has to be one a role actually installs to that path.
    if not re.search(r"src:\s*" + re.escape(os.path.basename(script_path)) + r"\s*\n\s*dest:\s*" + re.escape(script_path) + r"\b", unit):
        bad("ExecStart runs %s, which no task installs to that path" % script_path)
    # The required list has to be passed as a whole flag or omitted: a bare `--required`
    # whose value renders empty would consume `--warn-days` as its argument.
    if not re.search(r"cert_expiry_required_flag:\s*\"\{\{.*?if.*?else\s*''\s*\}\}\"", unit, re.S):
        bad("the unit interpolates the required list directly instead of a whole-flag conditional")

    certbot_defaults = yaml.safe_load(open(certbot_defaults_path))
    required = [c["name"] for c in certbot_defaults.get("certbot_dns_certs") or []]
    required += list(certbot_defaults.get("certbot_webroot_lineages") or [])
    if not required:
        bad("both certbot inventories are empty, so nothing would be monitored as required")
    values = {
        "cert_expiry_probe_live_dir": live_dir,
        "node_exporter_textfile_dir": "/var/lib/node_exporter/textfile_collector",
        "cert_expiry_required_flag": "--required " + ",".join(required),
        "cert_expiry_warn_days": warn,
        "cert_expiry_crit_days": crit,
    }
    rendered = re.sub(r"\{\{\s*([a-z_]+)\s*\}\}", lambda m: str(values.get(m.group(1), "")), tail)
    if "{{" in rendered or "}}" in rendered:
        bad("ExecStart still contains unrendered Jinja: %s" % rendered.strip())
    tokens = shlex.split(rendered)
    known = ("--live-dir", "--prom", "--required", "--warn-days", "--crit-days", "--now")
    unknown = [token for token in tokens if token.startswith("--") and token not in known]
    if unknown:
        bad("ExecStart passes flags the probe does not define: %s" % ", ".join(unknown))
    else:
        ok("ExecStart renders from this repo's values (%s) and passes no unknown flags" % ",".join(required[:2]))

    # Run the rendered command for real against a minted certificate. A swallowed or
    # missing argument makes argparse exit 2, which is precisely the unit-rendering
    # defect this check exists to catch, so it is reported as a failure rather than
    # escaping the harness as an exception.
    with tempfile.TemporaryDirectory() as scratch:
        live = os.path.join(scratch, "live")
        os.makedirs(os.path.join(live, "render-check.test"))
        subprocess.run(["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048",
                        "-keyout", os.path.join(live, "render-check.test", "privkey.pem"),
                        "-out", os.path.join(live, "render-check.test", "cert.pem"),
                        "-days", "40", "-subj", "/CN=render-check.test"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        tokens[tokens.index("--live-dir") + 1] = live
        tokens[tokens.index("--prom") + 1] = os.path.join(scratch, "cert_expiry.prom")
        spec = importlib.util.spec_from_file_location("cert_expiry_probe", probe_path)
        probe_module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(probe_module)
        captured = io.StringIO()
        try:
            with contextlib.redirect_stdout(captured), contextlib.redirect_stderr(captured):
                rc = probe_module.main(tokens)
        except SystemExit as exc:
            bad("the rendered ExecStart is not parseable (argparse exited %s): %s"
                % (exc.code, " ".join(tokens)))
        else:
            if rc != 0:
                bad("the rendered ExecStart exited %s: %s" % (rc, captured.getvalue()[-400:]))
            else:
                written = open(os.path.join(scratch, "cert_expiry.prom")).read()
                if 'cert_expiry_days{cert="render-check.test"}' not in written:
                    bad("the rendered command wrote no days series: %s" % written[-400:])
                elif 'cert_present{cert="%s"} 0' % required[0] not in written:
                    bad("the rendered command did not mark the required-but-absent lineages 0")
                else:
                    ok("the rendered ExecStart runs and reports the minted certificate + the required list")

# The thresholds come from group_vars, not from literals baked into the unit, so one
# edit moves the probe's summary, the unit's flags and (via the check above) the rules.
for flag, var in (("--warn-days", "cert_expiry_warn_days"), ("--crit-days", "cert_expiry_crit_days")):
    if not re.search(re.escape(flag) + r"\s*{{\s*" + re.escape(var) + r"\s*}}", unit):
        bad("ExecStart hard-codes %s instead of {{ %s }}" % (flag, var))
ok("ExecStart takes both thresholds from group_vars")

# The required-lineage list must come from the certbot role's inventory, otherwise a
# newly added certificate is unmonitored until somebody remembers this file.
for var in ('certbot_dns_certs', 'certbot_webroot_lineages'):
    if var not in group_vars:
        bad("cert_expiry_probe_required does not derive from %s; a new lineage would be unmonitored" % var)
ok("required lineages derive from both certbot inventories")

# --- 7. the monitor must be ABLE to read what it claims to monitor -------------
# Group membership was the model in #226, and it is wrong: /etc/letsencrypt/{live,archive} are
# 0700 (owner rwx, GROUP NOTHING, other nothing) on the head, so adding the probe account to the
# certbot group grants exactly nothing. Measured after #234 made the timer run at all:
#   $ sudo -u cert-expiry-probe ls /etc/letsencrypt/live
#   ls: cannot open directory '/etc/letsencrypt/live/': Permission denied
#   cert_expiry_probe_up 0        # and 15 lineages that exist, reported as cert_present 0
# A monitor that cannot read its input is only useful if it says so and is caught, so this checks
# for an explicit grant and for a converge-time proof of the read -- not for group membership,
# which this file used to assert as though it were the fix.
archive_dir = group_var('cert_expiry_probe_archive_dir')
if not archive_dir:
    bad("no cert_expiry_probe_archive_dir: live/<name>/cert.pem is a symlink into archive/, so "
        "traversing live alone is not enough")
    acl_blocks = []
else:
    # Split the task file into tasks and judge each ansible.posix.acl task on its own, so an
    # access-only grant for one directory cannot satisfy the inherited grant for the other.
    # The task file spells the paths as {{ cert_expiry_probe_* }}, so resolve them the way
    # section 6 resolves ExecStart before looking for a literal path in an ACL block.
    rendered_tasks = unit.replace("{{ cert_expiry_probe_live_dir }}", live_dir or "") \
                         .replace("{{ cert_expiry_probe_archive_dir }}", archive_dir or "")
    acl_blocks = [b for b in re.split(r"^\n?- name:", rendered_tasks, flags=re.M) if "ansible.posix.acl" in b]
    if not acl_blocks:
        bad("no ansible.posix.acl task: the probe account has no way into 0700 certbot directories")
    for path in (live_dir, archive_dir):
        if not any(path in b for b in acl_blocks):
            bad("%s has no ACL grant -- the probe account cannot traverse it" % path)
    inherited = [b for b in acl_blocks if re.search(r"default:\s*true", b)]
    if not inherited:
        bad("ACL grants are access-only: certbot creates a NEW lineage directory on every issuance, "
            "and without a default entry that directory inherits nothing -- the probe goes blind "
            "again the first time a certificate renews, on exactly the certificates that matter")
    elif archive_dir and not any(archive_dir in b and live_dir in b for b in inherited):
        bad("the inherited (default) grant does not cover both live and archive")
    joined = "\n".join(acl_blocks)
    if "permissions: rx" not in joined:
        bad("the ACL grant is not rx -- r alone cannot traverse a directory, x alone cannot list it")
    if re.search(r"permissions:\s*\w*w", joined):
        bad("an ACL grant includes w: this probe reads certificates and writes one textfile; a "
            "writable lineage tree would let a compromised collector plant a certificate")
    if "acl" not in unit.lower():
        bad("nothing installs the acl package; setfacl is what ansible.posix.acl shells out to")
    else:
        ok("both lineage trees granted rx to the probe account, access + inherited (default) entries")

if not re.search(r"become_user:\s*cert-expiry-probe", unit):
    bad("nothing runs the probe AS its own user during converge: group and ACL truth is only "
        "knowable from inside the account, which is what shipped broken twice")
elif not re.search(r"failed_when:.*(UNREADABLE|cannot read)", unit):
    bad("the as-user read is not gated on its output: it must fail the play when the probe reads "
        "nothing, instead of reporting changed=green over a blind collector")
else:
    ok("converge proves the read from inside the probe account and fails when it reads nothing")

# Alive-but-blind is a third state, and the only one of the three that neither rule below covers:
# NotRunning is absent(series) and Stale is an old timestamp -- both need the collector to have
# stopped. A probe that runs every 6h and reads nothing keeps the timestamp fresh and the series
# present, so without this rule the whole certificate service is silently absent.
blind = [(n, r) for n, r in rules.items() if re.search(r"cert_expiry_probe_up\s*==\s*0", r["expr"])]
if not blind:
    bad("no rule selects cert_expiry_probe_up: a probe that runs and reads nothing alerts as nothing")
else:
    for name, rule in blind:
        if rule.get("labels", {}).get("severity") not in ("critical", "warning"):
            bad("%s severity unusable: %r" % (name, rule.get("labels")))
        if not live_dir or live_dir not in " ".join(str(v) for v in rule.get("annotations", {}).values()):
            bad("%s does not name %s, where the operator has to look" % (name, live_dir))
    ok("a probe that is running but reading nothing is itself alertable")

for name in ('CertExpiryProbeNotRunning', 'CertExpiryProbeStale'):
    if name not in rules:
        bad("%s missing: a dead expiry monitor must itself be alertable" % name)
ok("the monitor of certificates has a monitor")

sys.exit(1 if failures else 0)
PY
rc=$?
[ "$rc" = 0 ] || fail=1
[ "$fail" = 0 ] && echo "PASS: certificate expiry alert consistency" || { echo "FAILURES: certificate expiry alert consistency"; exit 1; }
