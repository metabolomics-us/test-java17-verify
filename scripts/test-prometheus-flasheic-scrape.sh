#!/usr/bin/env bash
# test-prometheus-flasheic-scrape.sh -- the FlashEIC scrape job renders as the app needs it.
#
# FlashEIC's /metrics answers only with X-Admin-Token: <METRICS_TOKEN> (not Authorization), and
# aggregates ONE node's gunicorn workers, so each node must be a target of its own. This renders
# the real template with and without the credential and checks: no job without a token; with one,
# a job sending X-Admin-Token from the credential file to every node directly on :8080. When
# promtool is on PATH (the head), it also validates the rendered config the way the role does.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# --- the token parsing, run by ansible itself on sample env files -----------------
# The exact tasks the role runs (tasks/flasheic_metrics_token.yml), on localhost.
parse_fail=0
if ! command -v ansible-playbook >/dev/null 2>&1; then
  echo "  note: ansible-playbook not on PATH; token parsing cases skipped"
else
  work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
  check_token() {  # name, env-file content (or "<missing>"), expected token
    local env="$work/$1.env"
    if [ "$2" != "<missing>" ]; then printf '%s\n' "$2" > "$env"; fi
    cat > "$work/play.yml" <<YML
- hosts: localhost
  gather_facts: false
  become: false  # ansible.cfg sets become=True; CI hosts have no sudo
  vars: { flasheic_metrics_env_file: "$env" }
  tasks:
    - ansible.builtin.include_tasks: $ROOT/ansible/roles/monitoring/tasks/flasheic_metrics_token.yml
    - ansible.builtin.copy: { content: "{{ flasheic_metrics_token }}", dest: "$work/$1.out", mode: "0600" }
YML
    if ! ANSIBLE_NOCOLOR=1 ansible-playbook -i localhost, -c local "$work/play.yml" > "$work/$1.log" 2>&1; then
      echo "  FAIL: token parsing '$1': ansible-playbook failed"; sed 's/^/    /' "$work/$1.log" | tail -5; parse_fail=1; return
    fi
    if [ "$(cat "$work/$1.out")" = "$3" ]; then echo "  ok: token parsing '$1'"
    else echo "  FAIL: token parsing '$1': got '$(cat "$work/$1.out")', want '$3'"; parse_fail=1; fi
  }
  check_token bare        $'A=1\nMETRICS_TOKEN=abc123\nB=2'          abc123
  check_token export      'export METRICS_TOKEN=abc123'               abc123
  check_token dquoted     'METRICS_TOKEN="abc123"'                    abc123
  check_token squoted     "METRICS_TOKEN='abc123'"                    abc123
  check_token last-wins   $'METRICS_TOKEN=old\nMETRICS_TOKEN=new'     new
  check_token prefix-only $'NOT_METRICS_TOKEN=x\n#METRICS_TOKEN=y'     ''
  check_token empty-value 'METRICS_TOKEN='                            ''
  check_token no-key      'A=1'                                       ''
  check_token no-file     '<missing>'                                 ''
fi

# jinja2/yaml live in ansible's interpreter when the system python3 lacks them (e.g. Homebrew ansible).
PY=python3
if ! python3 -c 'import jinja2, yaml' 2>/dev/null && command -v ansible >/dev/null 2>&1; then
  PY="$(head -1 "$(command -v ansible)" | sed 's/^#!//')"
fi
"$PY" - "$ROOT" <<'PY'
import os, shutil, subprocess, sys, tempfile
import jinja2, yaml

root = sys.argv[1]
role = os.path.join(root, "ansible/roles/monitoring")
defaults = yaml.safe_load(open(os.path.join(role, "defaults/main.yml")))
failures = []
def ok(m): print("  ok: %s" % m)
def bad(m): print("  FAIL: %s" % m); failures.append(m)

env = jinja2.Environment(undefined=jinja2.StrictUndefined, extensions=["jinja2.ext.do"])
env.filters["bool"] = lambda v: str(v).lower() in ("1", "true", "yes", "on")
template = env.from_string(open(os.path.join(role, "templates/prometheus.yml.j2")).read())
base = dict(defaults, groups={"cluster": []}, hostvars={}, node_exporter_port=9100,
            slurm_exporter_port=9341, snmp_exporter_port=9116, postgres_storage_targets=[], mikrotik_snmp_targets=[],
            mcp_slots=[], ansible_managed="test", vault_prometheus_scrape_password="x",
            vault_librechat_metrics_secret="")

def jobs(**extra):
    text = template.render(**dict(base, **extra))
    return text, {j["job_name"]: j for j in yaml.safe_load(text)["scrape_configs"]}

_, without = jobs(flasheic_scrape_enabled=False)
(bad if "flasheic" in without else ok)("no flasheic job without a credential")

text, with_token = jobs(flasheic_scrape_enabled=True)
job = with_token.get("flasheic")
if not job:
    bad("no flasheic job although the credential is there")
else:
    header = (job.get("http_headers") or {}).get("X-Admin-Token") or {}
    if header.get("files") == [defaults["flasheic_metrics_token_file"]] and "authorization" not in job:
        ok("sends X-Admin-Token from %s" % defaults["flasheic_metrics_token_file"])
    else:
        bad("the app needs X-Admin-Token from the credential file, got %r" % job)
    targets = [t for sc in job["static_configs"] for t in sc["targets"]]
    want = [t["address"] for t in defaults["flasheic_metrics_targets"]]
    if targets == want and all(t.endswith(":8080") and not t.startswith("127.") for t in targets):
        ok("one target per node, directly on :8080: %s" % ", ".join(targets))
    else:
        bad("targets %r, want each node directly %r" % (targets, want))
    instances = [sc["labels"]["instance"] for sc in job["static_configs"]]
    (ok if len(set(instances)) == len(instances) else bad)("distinct instance labels %s" % instances)

promtool = shutil.which("promtool")
if not promtool:
    print("  note: promtool not on PATH; run on the head to validate the rendered config")
else:
    # Strip what this standalone render cannot provide (rule files on disk).
    doc = yaml.safe_load(text); doc.pop("rule_files", None)
    with tempfile.TemporaryDirectory() as d:
        token = os.path.join(d, "token"); open(token, "w").write("t")
        for j in doc["scrape_configs"]:
            if j["job_name"] == "flasheic":
                j["http_headers"]["X-Admin-Token"]["files"] = [token]
        cfg = os.path.join(d, "prometheus.yml"); yaml.safe_dump(doc, open(cfg, "w"))
        r = subprocess.run([promtool, "check", "config", "--syntax-only", cfg], capture_output=True, text=True)
        (ok if r.returncode == 0 else bad)("promtool check config: %s" % (r.stdout + r.stderr).strip().splitlines()[-1])

sys.exit(1 if failures else 0)
PY
render_status=$?
[ "$render_status" -eq 0 ] && [ "$parse_fail" -eq 0 ]
