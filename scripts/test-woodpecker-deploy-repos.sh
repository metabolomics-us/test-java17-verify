#!/usr/bin/env bash
# test-woodpecker-deploy-repos.sh — run the woodpecker_deploy_repos role's own
# validate and generate_keys task files on localhost, for real.
#
# WHY. The role registers GitHub deploy keys and Woodpecker secrets. Read-only
# was the only mode until the lab-board Pages publish needed one WRITE key, so
# the opt-in (read_only: false + write_reason, generate_key, secret_name) is
# checked here: what is refused, what the shipped entries normalize to, and that
# a head-generated key is root-only (here: owner-only), idempotent, and never
# printed. The Woodpecker/GitHub halves need the live API and are not run here.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROLE="$ROOT/ansible/roles/woodpecker_deploy_repos"
tmp="${KEEP_TMP:-$(mktemp -d)}"; [ -n "${KEEP_TMP:-}" ] || trap 'rm -rf "$tmp"' EXIT
pass=0; failn=0
ok(){ echo "  ok: $*"; pass=$((pass+1)); }
no(){ echo "  FAIL: $*"; failn=$((failn+1)); }

if ! command -v ansible-playbook >/dev/null 2>&1; then
  if [ "${STRICT_TOOLS:-0}" = "1" ]; then echo "FAIL: ansible-playbook not installed (STRICT_TOOLS=1)"; exit 1; fi
  echo "WARN: ansible-playbook not installed — skipping"; exit 0
fi

# Run from $tmp so the repo's ansible.cfg (vault password file, become) is not
# picked up; CI's ANSIBLE_CONFIG may still set become, so plays say become: false.
export ANSIBLE_ROLES_PATH="$ROOT/ansible/roles" ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0
export ANSIBLE_LOCALHOST_WARNING=0 ANSIBLE_INVENTORY_UNPARSED_WARNING=0 ANSIBLE_DEPRECATION_WARNINGS=0
unset ANSIBLE_INVENTORY
me="$(id -un)"; grp="$(id -gn)"

# play <name> <tasks_from> <extra vars yaml body, indented 4> -> runs, output in $tmp/<name>.out
play(){
  local name="$1" from="$2" vars="$3"
  cat > "$tmp/$name.yml" <<EOF
- hosts: localhost
  connection: local
  gather_facts: false
  become: false
  vars:
    woodpecker_deploy_repos_key_dir: $tmp/keys
    woodpecker_deploy_repos_key_owner: $me
    woodpecker_deploy_repos_key_group: $grp
$vars
  tasks:
    - ansible.builtin.include_role:
        name: woodpecker_deploy_repos
        tasks_from: validate
    - ansible.builtin.include_role:
        name: woodpecker_deploy_repos
        tasks_from: $from
      when: "'$from' != 'validate'"
    - ansible.builtin.copy:
        content: "{{ {'entries': woodpecker_deploy_repos_entries, 'gen': woodpecker_deploy_repos_genstate | default({})} | to_json }}"
        dest: $tmp/$name.json
        mode: "0600"
      changed_when: false   # test bookkeeping; keeps changed= about the role
      check_mode: false
EOF
  ( cd "$tmp" && ansible-playbook -i localhost, "$name.yml" -v ${CHECK:+--check} ) > "$tmp/$name.out" 2>&1
}
entry(){ # id repo extra-yaml-lines...
  printf '      - id: %s\n        repo: %s\n        github_id: 42\n' "$1" "$2"; shift 2
  for l in "$@"; do printf '        %s\n' "$l"; done
}
normalized(){ python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["entries"]))' "$tmp/$1.json" 2>/dev/null; }
gen(){ python3 -c 'import json,sys; g=json.load(open(sys.argv[1]))["gen"].get(sys.argv[2], {}); print(g.get(sys.argv[3], ""))' "$tmp/$1.json" "$2" "$3" 2>/dev/null; }

[ -f "$ROLE/tasks/validate.yml" ] && [ -f "$ROLE/tasks/generate_keys.yml" ] \
  && ok "validate.yml and generate_keys.yml present" || { no "task files missing"; exit 1; }

echo "--- the shipped entries pass, and the lab-board entry is the one write key"
if play shipped validate ""; then ok "shipped woodpecker_deploy_repos_list validates"
else no "shipped list refused: $(grep -E 'FAILED|msg' "$tmp/shipped.out" | head -5)"; fi
norm="$(normalized shipped)"
python3 - "$norm" <<'PY' && ok "lab-board: write, generated key, secret wcmc_lab_board_pages_deploy_key, events [push]; all others read-only with <id>_deploy_ssh_key" || no "shipped normalization wrong: $norm"
import json, sys
es = json.loads(sys.argv[1])
lb = [e for e in es if e["repo"] == "metabolomics-us/wcmc-lab-board"]
assert len(lb) == 1, lb
lb = lb[0]
assert lb["read_only"] is False and lb["write_reason"], lb
assert lb["generate_key"] is True and lb["value_var"] == "", lb
assert lb["secret_name"] == "wcmc_lab_board_pages_deploy_key", lb
assert lb["events"] == ["push"], lb
assert lb["key_path"].endswith("/wcmc_lab_board_pages/github_ed25519"), lb
others = [e for e in es if e is not lb]
assert others and all(e["read_only"] is True for e in others), "a non-lab-board entry is not read-only"
assert all(e["secret_name"] == e["id"] + "_deploy_ssh_key" for e in others)
assert all(not e["generate_key"] for e in others)
PY

echo "--- refusals: each names its reason"
refuse(){ # name expected-regex vars
  if play "$1" validate "$3"; then no "$1: accepted, should be refused"
  elif grep -qE "$2" "$tmp/$1.out"; then ok "$1: refused ($2)"
  else no "$1: refused without the expected reason: $(grep -E 'msg' "$tmp/$1.out" | head -3)"; fi
}
refuse write-no-reason 'needs a write_reason' "    woodpecker_deploy_repos_list:
$(entry w o/w 'generate_key: true' 'read_only: false')"
refuse write-blank-reason 'needs a write_reason' "    woodpecker_deploy_repos_list:
$(entry w o/w 'generate_key: true' 'read_only: false' "write_reason: '   '")"
refuse two-sources 'two sources' "    woodpecker_deploy_repos_list:
$(entry g o/g 'generate_key: true' 'value_var: vault_x')"
refuse no-key 'no key source' "    woodpecker_deploy_repos_list:
$(entry n o/n)"
refuse bad-secret-name 'secret_name' "    woodpecker_deploy_repos_list:
$(entry s o/s 'generate_key: true' 'secret_name: has-dash')"
refuse dup-secret 'duplicate' "    woodpecker_deploy_repos_list:
$(entry a o/x 'generate_key: true' 'secret_name: same')
$(entry b o/x 'generate_key: true' 'secret_name: same')"
refuse dup-id 'duplicate' "    woodpecker_deploy_repos_list:
$(entry a o/x 'generate_key: true')
$(entry a o/y 'generate_key: true')"

echo "--- a value_var-only entry (no GitHub deploy key) is accepted and left out of the keyed list"
if play vaultonly validate "    woodpecker_deploy_repos_list:
$(entry v o/v 'value_var: vault_v')"; then ok "value_var-only entry validates"
else no "value_var-only entry refused: $(grep -E 'msg' "$tmp/vaultonly.out" | head -3)"; fi
python3 - "$(normalized shipped)" <<'PY' && ok "shipped: insight's secret is push-only; wcmc_data_portal has no key_path" || no "shipped insight/data-portal entries wrong"
import json, sys
es = {e["id"]: e for e in json.loads(sys.argv[1])}
assert es["insight"]["events"] == ["push"], es["insight"]["events"]
assert es["wcmc_data_portal"]["key_path"] == "" and es["wcmc_data_portal"]["value_var"], es["wcmc_data_portal"]
PY

echo "--- defaults: read-only, <id>_deploy_ssh_key, [push]; same secret name on two repos is fine"
if play defaults validate "    woodpecker_deploy_repos_list:
$(entry plain o/p 'key_path: /k/github_ed25519')
$(entry a o/x 'generate_key: true' 'secret_name: same')
$(entry b o/y 'generate_key: true' 'secret_name: same')"; then
  python3 - "$(normalized defaults)" <<'PY' && ok "unset fields default to read-only, plain_deploy_ssh_key, events [push]" || no "defaults wrong"
import json, sys
p = json.loads(sys.argv[1])[0]
assert p["read_only"] is True and p["secret_name"] == "plain_deploy_ssh_key" and p["events"] == ["push"], p
assert p["generate_key"] is False and p["key_path"] == "/k/github_ed25519", p
PY
else no "defaults play refused: $(grep -E 'msg' "$tmp/defaults.out" | head -3)"; fi

echo "--- generate_keys: owner-only ed25519 pair, idempotent, private half never printed"
gen_vars="    woodpecker_deploy_repos_list:
$(entry gk o/gk 'generate_key: true' 'read_only: false' 'write_reason: test')
$(entry plain o/p 'key_path: /nonexistent/github_ed25519')"
if play gen1 generate_keys "$gen_vars"; then ok "first run generates"; else no "generate run failed: $(tail -20 "$tmp/gen1.out")"; fi
k="$tmp/keys/gk/github_ed25519"
[ -f "$k" ] && [ -f "$k.pub" ] && ok "pair at <key_dir>/<id>/github_ed25519(.pub)" || no "key pair missing at $k"
grep -q '^ssh-ed25519 ' "$k.pub" 2>/dev/null && ok "public half is ed25519" || no "public half not ed25519"
mode(){ stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }   # GNU first: GNU stat -f is filesystem stat
[ "$(mode "$k")" = 600 ] && ok "private key mode 0600" || no "private key mode $(mode "$k")"
[ "$(mode "$tmp/keys")" = 700 ] && [ "$(mode "$tmp/keys/gk")" = 700 ] && ok "key dirs mode 0700" || no "key dir modes $(mode "$tmp/keys") $(mode "$tmp/keys/gk")"
[ "$(find "$tmp/keys" -name github_ed25519 | wc -l | tr -d ' ')" = 1 ] && ok "only the generate_key entry got a key" || no "keys made: $(find "$tmp/keys" -name 'github_ed25519*')"
grep -q 'changed=[1-9]' "$tmp/gen1.out" && ok "first run reports changed" || no "first run reported no change"
sum1="$(cksum < "$k")"
if play gen2 generate_keys "$gen_vars"; then
  grep -q 'changed=0' "$tmp/gen2.out" && ok "second run changed=0" || no "second run not idempotent: $(grep -E 'changed=' "$tmp/gen2.out")"
else no "second generate run failed"; fi
[ "$(cksum < "$k")" = "$sum1" ] && ok "existing key kept, not regenerated" || no "key was regenerated"
body="$(sed -n '2,3p' "$k" | cut -c1-40)"
if grep -q 'PRIVATE KEY' "$tmp/gen1.out" "$tmp/gen2.out" || { [ -n "$body" ] && grep -qF "$body" "$tmp/gen1.out" "$tmp/gen2.out"; } \
   || grep -qF "$(base64 < "$k" | tr -d '\n' | cut -c1-40)" "$tmp/gen1.out" "$tmp/gen2.out"; then
  no "private key material appears in ansible -v output"
else ok "private key material absent from -v output (raw and base64)"; fi

echo "--- the secret-synced marker: a key the secret does not hold stays stale until synced"
# The Woodpecker half writes <key>.secret-synced (sha256 of the .pub's type+key)
# after creating/replacing the secret; here the test writes it the same way.
want_sha="$(awk '{printf "%s %s", $1, $2}' "$k.pub" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)"
[ "$(gen gen2 gk pub_sha)" = "$want_sha" ] && ok "pub_sha = sha256 of the .pub's type and key" || no "pub_sha $(gen gen2 gk pub_sha) != $want_sha"
[ "$(gen gen2 gk stale)" = True ] && ok "no marker yet: stale (the secret would be created/replaced)" || no "no marker but stale=$(gen gen2 gk stale)"
[ "$(gen gen2 gk readable)" = True ] && ok "private key readable for the secret value" || no "readable=$(gen gen2 gk readable)"
[ "$(gen gen2 plain stale)" = "" ] && ok "non-generate entries have no generated-key state" || no "plain entry got generated-key state"
printf '%s\n' "$want_sha" > "$k.secret-synced"
play synced generate_keys "$gen_vars" || no "synced run failed"
[ "$(gen synced gk stale)" = False ] && ok "marker matches: not stale, the secret is left alone" || no "matching marker but stale=$(gen synced gk stale)"
# The reviewed bug: the key is lost and regenerated by a run that never reaches
# the Woodpecker half (--tags github_deploy_keys, or a failure in between).
rm -f "$k" "$k.pub"
play regen generate_keys "$gen_vars" || no "regenerate run failed"
[ "$(gen regen gk stale)" = True ] && ok "regenerated key: stale" || no "regenerated key not stale"
play later generate_keys "$gen_vars" || no "later run failed"
grep -q 'changed=0' "$tmp/later.out" && [ "$(gen later gk stale)" = True ] \
  && ok "a LATER run with no keypair change still sees the secret as stale (rotation is not lost)" \
  || no "rotation lost on a later run: stale=$(gen later gk stale) $(grep -E 'changed=' "$tmp/later.out")"

echo "--- check mode: a key not generated yet is 'would create', not a failure, and nothing is written"
rm -rf "$tmp/keys"
if CHECK=1 play checkmode generate_keys "$gen_vars"; then ok "check-mode run succeeds without the key"
else no "check mode failed: $(grep -E 'FAILED|msg' "$tmp/checkmode.out" | head -3)"; fi
[ ! -e "$tmp/keys" ] && ok "check mode created nothing" || no "check mode wrote $(ls -R "$tmp/keys")"
[ "$(gen checkmode gk pending)" = True ] && [ "$(gen checkmode gk readable)" = False ] \
  && ok "pending (would create) and not readable" || no "check-mode state pending=$(gen checkmode gk pending) readable=$(gen checkmode gk readable)"

echo "--- the task files use the normalized entries and per-entry access"
G="$ROLE/tasks/github_keys.yml"; W="$ROLE/tasks/woodpecker.yml"
grep -qE "read_only=\{\{ 'true' if item.read_only else 'false' \}\}" "$G" && ok "gh POST sends the entry's read_only" || no "gh POST read_only not per entry"
grep -q 'read_only=true' "$G" && no "a hardcoded read_only=true remains" || ok "no hardcoded read_only=true"
grep -q "when: item.read_only and item.match != {} and not item.match.read_only" "$G" \
  && ok "read-only entries still fail on a write key" || no "read-only assertion missing"
grep -q "_deploy_ssh_key" "$W" && no "woodpecker.yml still hardcodes <id>_deploy_ssh_key" || ok "secret name comes from the entry"
grep -q "woodpecker_deploy_repos_list" "$G" "$W" "$ROLE/tasks/generate_keys.yml" \
  && no "a task file loops the raw list, not the normalized entries" || ok "task files loop the normalized entries"
# PyYAML from ansible's own interpreter (always present there; maybe not in python3).
apy="$(head -1 "$(command -v ansible-playbook)" | sed 's/^#! *//')"
case "$apy" in */env\ *) apy="${apy#*/env }";; esac
$apy - "$W" <<'PY' && ok "every Woodpecker API (uri) task is no_log" || no "a uri task in woodpecker.yml lacks no_log: true"
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
assert all(t.get("no_log") is True for t in tasks if "ansible.builtin.uri" in t)
PY
grep -q "item.secret == {} or item.rotated" "$W" && grep -q "secret-synced" "$W" \
  && ok "the marker is written after create/replace" || no "woodpecker.yml does not write the secret-synced marker"

echo "passed $pass, failed $failn"
[ "$failn" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
