#!/usr/bin/env bash
# test-review-workers.sh -- roles/review_workers (the PR reviewer fan-out's whiteale side).
#
# No mocks: the role's REAL validation tasks run under ansible-playbook with good
# and hostile values; its REAL templates are rendered by `ansible -m template`
# with the role defaults plus test values and checked: the worker config is
# JSON with only the keys review-worker.py accepts, every path under the BeeGFS
# home, partition low, the head forbidden; the key options are a restricted
# forced command. Nothing talks to a host.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
R="$ROOT/ansible/roles/review_workers"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

for tool in ansible ansible-playbook python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    if [ "${STRICT_TOOLS:-0}" = 1 ]; then echo "FAIL: $tool missing (STRICT_TOOLS=1)"; exit 1; fi
    echo "SKIP: $tool not installed"; exit 0
  fi
done
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/ansible.cfg" <<CFG
[defaults]
roles_path = $ROOT/ansible/roles
collections_path = $ROOT/ansible/.ansible/collections:$HOME/.ansible/collections:/usr/share/ansible/collections
CFG
export ANSIBLE_CONFIG="$tmp/ansible.cfg"
ssh-keygen -q -t ed25519 -N '' -C 'herdr-review-gate' -f "$tmp/key"
PUB="$(cat "$tmp/key.pub")"
REF=0123456789abcdef0123456789abcdef01234567
SUM=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
cat > "$tmp/good.yml" <<VARS
review_workers_enabled: true
review_workers_worker_ref: "$REF"
review_workers_worker_sha256: "$SUM"
review_workers_allowed_secrets: [REVIEW_CLAUDE_OAUTH_TOKEN_1, REVIEW_ANTHROPIC_API_KEY]
review_workers_secrets: {REVIEW_CLAUDE_OAUTH_TOKEN_1: not-a-real-value}
review_workers_coordinator_pubkey: "$PUB"
review_workers_from: "128.120.0.0/16"
VARS

validate(){ # <extra vars file> -> exit status of the role's validate.yml
  cat > "$tmp/validate.yml" <<'PLAY'
- hosts: localhost
  gather_facts: false
  vars_files: ["{{ defaults_file }}", "{{ vars_file }}"]
  tasks:
    - ansible.builtin.import_tasks: "{{ role_dir }}/tasks/validate.yml"
PLAY
  ( cd "$tmp" && ansible-playbook -i localhost, -c local validate.yml -e "defaults_file=$R/defaults/main.yml" \
      -e "vars_file=$1" -e "role_dir=$R" -e inventory_hostname=kvm-node-12 ) >"$tmp/validate.out" 2>&1
}

echo "-- validation"
if validate "$tmp/good.yml"; then ok "good settings pass"; else sed 's/^/    /' "$tmp/validate.out"; bad "good settings refused"; fi
hostile(){ # <description> <yaml line to append>
  cp "$tmp/good.yml" "$tmp/bad.yml"; printf '%s\n' "$2" >> "$tmp/bad.yml"
  if validate "$tmp/bad.yml"; then bad "accepted: $1"; else ok "refused: $1"; fi
}
hostile "sudo account (cluster_users sudo)"  'cluster_users: [{name: review-worker, uid: 1101, sudo: true, pubkeys: []}]'
hostile "account with cluster_users pubkeys"  'cluster_users: [{name: review-worker, uid: 1101, pubkeys: ["ssh-ed25519 AAAA x"]}]'
hostile "floating worker ref"            'review_workers_worker_ref: main'
hostile "missing worker checksum"        'review_workers_worker_sha256: ""'
hostile "lowercase secret name"          'review_workers_allowed_secrets: [token]'
hostile "vault secret not allowed"       'review_workers_secrets: {OTHER_SECRET: x}'
hostile "rsa or junk key"                'review_workers_coordinator_pubkey: "ssh-rsa AAAA x; rm -rf /"'
hostile "from= injection"                'review_workers_from: "1.2.3.4\",command=\"sh"'
hostile "path traversal in home"         'review_workers_home: /mnt/beegfs/home/../../etc'
hostile "partition with spaces"          'review_workers_partition: "low --qos=high"'
hostile "quote in the worker root"       'review_workers_root: "/opt/x\" gate; sh -c \"id"'
hostile "traversal in the state dir"     'review_workers_state: /mnt/beegfs/home/review-worker/../../root'
hostile "space in the secrets dir"       'review_workers_secrets_dir: "/a b"'
hostile "non-numeric memory limit"       'review_workers_max_mem_mib: 8G'
hostile "zero time limit"                'review_workers_max_time_s: 0'
hostile "trailing newline in a path"     'review_workers_root: "/opt/x\n"'
hostile "gc minute out of range"         'review_workers_gc_minute: 75'
hostile "keep_hours zero"                'review_workers_keep_hours: 0'
hostile "newline in a secret name"       'review_workers_allowed_secrets: ["REVIEW_X\n"]'

echo "-- the real cluster_users entry"
ANSIBLE_PY="$(head -1 "$(command -v ansible)" | sed -n 's/^#! *//p')"; [ -x "${ANSIBLE_PY%% *}" ] || ANSIBLE_PY=python3   # the interpreter that has PyYAML
"$ANSIBLE_PY" - "$ROOT/ansible/group_vars/all/users.yml" "$R/defaults/main.yml" <<'PY' && ok "review-worker: unique uid, no sudo, no pubkeys, not a person's account" || bad "cluster_users entry"
import sys, yaml
users = yaml.safe_load(open(sys.argv[1]))["cluster_users"]
user = yaml.safe_load(open(sys.argv[2]))["review_workers_user"]
mine = [u for u in users if u["name"] == user]
assert len(mine) == 1, "the default account is not exactly one cluster_users entry"
u = mine[0]
assert u["uid"] >= 1000 and sum(x["uid"] == u["uid"] for x in users) == 1, "uid"
assert not u.get("sudo") and not u.get("pubkeys"), "sudo or pubkeys"
PY

echo "-- rendered config and key options"
render(){ # <template> <dest>
  ( cd "$tmp" && ansible -i localhost, localhost -c local -m ansible.builtin.template \
      -a "src=$R/templates/$1 dest=$2" -e "@$R/defaults/main.yml" -e "@$tmp/good.yml" \
      -e inventory_hostname=kvm-node-12 ) >"$tmp/render.out" 2>&1 || { sed 's/^/    /' "$tmp/render.out"; return 1; }
}
if render config.json.j2 "$tmp/config.json" && render key-options.j2 "$tmp/key-options"; then
  ok "templates render"
  python3 - "$tmp/config.json" <<'PY' && ok "config: worker keys only, BeeGFS paths, partition low, head forbidden" || bad "config check"
import json, sys
c = json.load(open(sys.argv[1]))
known = {"jobs_dir", "mirrors_dir", "scratch_dir", "secrets_dir", "allowed_secrets", "claude", "python", "git", "sbatch",
         "squeue", "sacct", "scancel", "partition", "nice", "job_name", "extra_sbatch", "max_cpus", "max_mem_mib",
         "max_time_s", "max_turns", "max_jobs", "forbidden_hosts", "keep_hours"}      # review-worker.py DEFAULTS
# NOTE: hand-copied from herdr-engineering deploy/ci-review/review-worker.py. It cannot be checked against the
# pinned file offline (the pin is empty until the owner enables the role); re-copy it when the pin is bumped.
assert set(c) <= known, set(c) - known
for k in ("jobs_dir", "mirrors_dir", "secrets_dir", "claude"):
    assert c[k].startswith("/mnt/beegfs/home/review-worker/"), (k, c[k])
assert c["secrets_dir"] == "/mnt/beegfs/home/review-worker/.config/herdr-engineering/secrets"
assert c["partition"] == "low" and c["forbidden_hosts"] == ["kvm-node-12"]
assert c["allowed_secrets"] == ["REVIEW_CLAUDE_OAUTH_TOKEN_1", "REVIEW_ANTHROPIC_API_KEY"]
assert c["claude"].endswith("/claude/2.1.351/claude") and all(isinstance(c[k], int) for k in ("max_jobs", "nice"))
assert "not-a-real-value" not in open(sys.argv[1]).read()
PY
  opts="$(tr -d '\n' < "$tmp/key-options")"
  case "$opts" in
    'restrict,from="128.120.0.0/16",command="/usr/bin/python3 /mnt/beegfs/home/review-worker/.local/share/herdr-review/bin/review-worker.py --config /mnt/beegfs/home/review-worker/.local/share/herdr-review/config.json gate"')
      ok "key options: restrict + from + forced gate command" ;;
    *) bad "key options: $opts" ;;
  esac
else
  bad "templates did not render"
fi

echo "-- disabled role changes nothing"
# The REAL role, run against this machine with its defaults (review_workers_enabled false): every task must be
# skipped and nothing changed. --check as a second guard, so a regression cannot touch this host either.
cat > "$tmp/disabled.yml" <<'PLAY'
- hosts: localhost
  gather_facts: false
  roles: [review_workers]
PLAY
if ( cd "$tmp" && ansible-playbook -i localhost, -c local --check disabled.yml -e inventory_hostname=kvm-node-12 ) \
     >"$tmp/disabled.out" 2>&1 && grep -Eq 'localhost +: ok=0 +changed=0 +unreachable=0 +failed=0 +skipped=[1-9]' "$tmp/disabled.out"; then
  ok "role with defaults: every task skipped, nothing changed"
else sed 's/^/    /' "$tmp/disabled.out"; bad "role with defaults did something"; fi
if grep -q '^review_workers_enabled: false$' "$R/defaults/main.yml"; then ok "off by default"; else bad "on by default"; fi

[ "$fail" = 0 ] && echo "test-review-workers: PASS" || echo "test-review-workers: FAIL"
exit "$fail"
