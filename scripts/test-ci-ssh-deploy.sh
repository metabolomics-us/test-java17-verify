#!/usr/bin/env bash
# test-ci-ssh-deploy.sh -- the shared forced-command deploy role (roles/ci_ssh_deploy).
#
# No mocks, no fake API server:
#  * the role's REAL templates are rendered by `ansible -m template` with the
#    role's defaults and vars and a test vars file defining two services;
#  * the role's validation tasks run for real (good and hostile entries), and
#    ansible.posix.authorized_key writes the key line into a temp file exactly
#    as the role calls it;
#  * the installed scripts (files/ci-deploy-request, files/ci-deploy-run) pass
#    `shellcheck -S style` and run as real bash processes with
#    DRY_RUN=1 (CI_DEPLOY_CONF_DIR / CI_DEPLOY_LOCK_DIR point at the temp dir;
#    both scripts honour them only together with DRY_RUN=1);
#  * ci-deploy-run verifies against the REAL GitHub API with the token of
#    `gh auth token`, on this repo's own commits. Skipped (with a message) when
#    gh is not installed or not authenticated, e.g. on the CI agents.
# The token only ever exists in a 0600 file inside the temp dir the trap
# removes; it is never printed (the output is checked for it).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
R="$ROOT/ansible/roles/ci_ssh_deploy"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

for tool in ansible ansible-playbook shellcheck; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    if [ "${STRICT_TOOLS:-0}" = 1 ]; then echo "FAIL: $tool missing (STRICT_TOOLS=1)"; exit 1; fi
    echo "SKIP: $tool not installed"; exit 0
  fi
done
tmp="$(mktemp -d)"; lockpid=
trap '[ -n "$lockpid" ] && kill "$lockpid" 2>/dev/null; rm -rf "$tmp"' EXIT
me="$(id -un)"
cat > "$tmp/ansible.cfg" <<EOF
[defaults]
roles_path = $ROOT/ansible/roles
collections_path = $ROOT/ansible/.ansible/collections:$HOME/.ansible/collections:/usr/share/ansible/collections
EOF
export ANSIBLE_CONFIG="$tmp/ansible.cfg"
mkdir -p "$tmp/conf" "$tmp/lock"
ssh-keygen -q -t ed25519 -N '' -C 'woodpecker demo deploy' -f "$tmp/cikey"
PUB="$(cat "$tmp/cikey.pub")"

# Two services: "demo" (defaults: created account demo-deploy, run as root via
# sudo) and "selfrun" (an existing account = this user, run_as = that account,
# so no sudo; its own from and lock wait).
cat > "$tmp/vars.yml" <<EOF
ci_ssh_deploy_services:
  - id: demo
    repo: metabolomics-us/fiehnlab-slurm-cluster
    context: ci/woodpecker/push/gates
    command: /usr/local/sbin/demo-deploy
    pubkey: "$PUB"
    github_token_file: /etc/ci-deploy/demo.token
  - id: selfrun
    repo: metabolomics-us/fiehnlab-slurm-cluster
    context: ci/woodpecker/push/gates
    account: "$me"
    create_account: false
    run_as: "$me"
    from: "192.168.5.0/24"
    lock_wait_seconds: 2
    command: /usr/bin/true
    env:
      GREETING: "hello world"
      DEPLOY_ENV: test
    github_token_file: "$tmp/token"
EOF
VARS=(-e "@$R/defaults/main.yml" -e "@$R/vars/main.yml" -e "@$tmp/vars.yml")
render(){ # <template> <dest> <service index>
  ( cd "$tmp" && ansible -i localhost, localhost -c local -e ansible_become=false \
      -m ansible.builtin.template -a "src=$R/templates/$1 dest=$2" "${VARS[@]}" \
      -e "{\"ci_ssh_deploy_svc\": \"{{ ci_ssh_deploy_services[$3] }}\"}" ) >"$tmp/render.err" 2>&1 \
    || { sed 's/^/    render: /' "$tmp/render.err" >&2; return 1; }
}

echo "-- role validation and syntax"
cat > "$tmp/validate.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  tasks:
    - name: Run the role's own validation
      ansible.builtin.include_role:
        name: ci_ssh_deploy
        tasks_from: validate.yml
EOF
validate(){ ( cd "$tmp" && ansible-playbook -i localhost, -c local "$tmp/validate.yml" "$@" ) >"$tmp/val.out" 2>&1; }
validate -e "@$tmp/vars.yml" && ok "validation passes for the test services" || { sed 's/^/    /' "$tmp/val.out"; bad "validation rejects the test services"; }
validate -e '{"ci_ssh_deploy_services": []}' && ok "validation passes for no services" || bad "validation rejects []"
reject(){ # <label> <json for one service, merged over a valid one>
  local base='{"id":"x","repo":"o/r","context":"ci/woodpecker/push/ci","command":"/usr/bin/true","github_token_file":"/etc/t"}'
  local svc; svc=$(python3 -c 'import json,sys; b=json.loads(sys.argv[1]); b.update(json.loads(sys.argv[2])); print(json.dumps(b))' "$base" "$2")
  if validate -e "{\"ci_ssh_deploy_services\": [$svc]}"; then bad "validation accepted: $1"; else ok "validation rejects: $1"; fi
}
reject "id with a dot" '{"id":"a.b"}'
reject "id with a space" '{"id":"a b"}'
reject "repo with a semicolon" '{"repo":"o/r;id"}'
reject "repo without org" '{"repo":"r"}'
reject "relative command" '{"command":"deploy.sh"}'
reject "command with a space" '{"command":"/usr/bin/x -y"}'
reject "context with a newline" '{"context":"a\nb"}'
reject "from with a quote" '{"from":"1.2.3.4\",command=\"/bin/sh"}'
reject "pubkey carrying options" '{"pubkey":"command=\"/bin/sh\" ssh-ed25519 AAAA x"}'
reject "env key with a dash" '{"env":{"A-B":"x"}}'
reject "lock wait not a number" '{"lock_wait_seconds":"10; id"}'
reject "run_as with a space" '{"run_as":"a b"}'
reject "missing token file" '{"github_token_file":""}'
reject "token file AND token command" '{"github_token_command":"/usr/local/sbin/mint"}'
reject "relative token command" '{"github_token_file":"","github_token_command":"mint"}'
validate -e '{"ci_ssh_deploy_services": [{"id":"x","repo":"o/r","context":"c","command":"/x","github_token_command":"/usr/local/sbin/mint"}]}' \
  && ok "validation accepts github_token_command instead of a token file" || bad "validation rejects github_token_command"
reject "branch with a space" '{"branch":"de ploy"}'
reject "branch with a semicolon" '{"branch":"deploy;id"}'
reject "branch with .." '{"branch":"a/../b"}'
validate -e '{"ci_ssh_deploy_services": [{"id":"x","repo":"o/r","branch":"deploy","context":"c","command":"/x","github_token_file":"/t"}]}' \
  && ok "validation accepts branch: deploy" || bad "validation rejects branch: deploy"
if validate -e '{"ci_ssh_deploy_services": [{"id":"a","repo":"o/r","context":"c","command":"/x","github_token_file":"/t","account":"same"},{"id":"b","repo":"o/r","context":"c","command":"/x","github_token_file":"/t","account":"same"}]}'; then
  bad "validation accepted two services on one account"; else ok "validation rejects two services on one account"; fi
if validate -e '{"ci_ssh_deploy_services": [{"id":"a","repo":"o/r","context":"c","command":"/x","github_token_file":"/t"},{"id":"a","repo":"o/r","context":"c","command":"/x","github_token_file":"/t","account":"other"}]}'; then
  bad "validation accepted a duplicate id"; else ok "validation rejects a duplicate id"; fi

cat > "$tmp/apply.yml" <<'EOF'
- hosts: all
  become: true
  roles:
    - ci_ssh_deploy
EOF
( cd "$tmp" && ansible-playbook -i localhost, "$tmp/apply.yml" -e "@$tmp/vars.yml" --syntax-check ) >"$tmp/syn.out" 2>&1 \
  && ok "ansible-playbook --syntax-check applying the role" || { sed 's/^/    /' "$tmp/syn.out"; bad "syntax-check"; }

echo "-- templates"
render ci-deploy.conf.j2 "$tmp/conf/demo.conf" 0 && ok "conf renders (demo)" || bad "conf does not render (demo)"
render ci-deploy.conf.j2 "$tmp/conf/selfrun.conf" 1 && ok "conf renders (selfrun)" || bad "conf does not render (selfrun)"
render ci-deploy-sudoers.j2 "$tmp/sudoers" 0 && ok "sudoers renders" || bad "sudoers does not render"
render authorized-key.j2 "$tmp/ak.line" 0 && ok "authorized key line renders" || bad "authorized key line does not render"
render authorized-key.j2 "$tmp/ak.line1" 1 || bad "authorized key line does not render (selfrun)"

bash -n "$tmp/conf/demo.conf" && ok "conf is valid shell" || bad "conf is not valid shell"
( set -eu; . "$tmp/conf/selfrun.conf"
  [ "$ID" = selfrun ] && [ "$REPO" = metabolomics-us/fiehnlab-slurm-cluster ] && [ "$CONTEXT" = ci/woodpecker/push/gates ] \
  && [ "$RUN_AS" = "$me" ] && [ "$COMMAND" = /usr/bin/true ] && [ "$LOCK_WAIT" = 2 ] && [ "$TOKEN_FILE" = "$tmp/token" ] && [ -z "$TOKEN_COMMAND" ] \
  && [ "$ENV_GREETING" = "hello world" ] && [ "$ENV_DEPLOY_ENV" = test ] ) \
  && ok "conf values round-trip through the shell (env with a space included)" || bad "conf values: $(cat "$tmp/conf/selfrun.conf")"
( set -eu; . "$tmp/conf/demo.conf"; [ "$RUN_AS" = root ] && [ "$LOCK_WAIT" = 1800 ] && [ -z "$BRANCH" ] ) && ok "conf defaults: run_as root, lock wait 1800, BRANCH empty (default branch)" || bad "conf defaults"

want="restrict,from=\"128.120.143.36/32,128.120.143.172/32,169.237.233.0/24\",command=\"/usr/local/bin/ci-deploy-request demo\" $PUB"
[ "$(cat "$tmp/ak.line")" = "$want" ] && ok "authorized key line is exactly restrict,from=<default>,command=<request demo> <pubkey>" || bad "authorized key line: $(cat "$tmp/ak.line")"
[ "$(cat "$tmp/ak.line1")" = "restrict,from=\"192.168.5.0/24\",command=\"/usr/local/bin/ci-deploy-request selfrun\" " ] \
  && ok "per-service from overrides the default; no pubkey renders no key" || bad "selfrun key line: $(cat "$tmp/ak.line1")"

# The module the role uses, on a temp file: exclusive replaces a stray key,
# writes exactly the rendered line, and a second run changes nothing.
cat > "$tmp/ak.yml" <<EOF
- hosts: localhost
  gather_facts: false
  vars:
    ci_ssh_deploy_svc: "{{ ci_ssh_deploy_services[0] }}"
  tasks:
    - name: Same call as roles/ci_ssh_deploy/tasks/service.yml, into a temp file
      ansible.posix.authorized_key:
        user: "$me"
        path: "$tmp/authorized_keys"
        exclusive: true
        manage_dir: false
        key: "{{ lookup('ansible.builtin.template', '$R/templates/authorized-key.j2') | trim }}"
EOF
printf '%s\n' "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl stray" > "$tmp/authorized_keys"
if ( cd "$tmp" && ansible-playbook -i localhost, -c local "$tmp/ak.yml" "${VARS[@]}" ) >"$tmp/ak.out" 2>&1; then
  [ "$(cat "$tmp/authorized_keys")" = "$want" ] && ok "authorized_key (exclusive) leaves exactly the one line" \
    || bad "authorized_keys after the module: $(cat "$tmp/authorized_keys")"
  ( cd "$tmp" && ansible-playbook -i localhost, -c local "$tmp/ak.yml" "${VARS[@]}" ) >"$tmp/ak2.out" 2>&1
  grep -q 'changed=0' "$tmp/ak2.out" \
    && ok "authorized_key is idempotent with that line" || bad "authorized_key re-run changes the file"
else
  sed 's/^/    /' "$tmp/ak.out"; bad "ansible.posix.authorized_key run failed"
fi

line=$(grep -v '^#' "$tmp/sudoers")
wants="demo-deploy ALL=(root) NOPASSWD: /usr/local/sbin/ci-deploy-run demo $(printf '[0-9a-f]%.0s' $(seq 40))"
[ "$line" = "$wants" ] && ok "sudoers allows exactly ci-deploy-run demo + 40 hex classes" || bad "sudoers line: $line"
grep -q '[*?]' <<<"$line" && bad "sudoers line contains a wildcard" || ok "sudoers line has no * or ?"
if command -v visudo >/dev/null 2>&1; then
  # macOS ships visudo too (sudo 1.9); it checks the same grammar.
  visudo -cf "$tmp/sudoers" >/dev/null 2>&1 && ok "visudo -cf accepts the drop-in" || bad "visudo -cf rejects the drop-in"
else
  echo "  WARN: visudo not installed; sudoers syntax not machine-checked"
fi
use_sudo(){ ( cd "$tmp" && ansible -i localhost, localhost -c local -m debug -a var=ci_ssh_deploy_use_sudo "${VARS[@]}" \
  -e "{\"ci_ssh_deploy_svc\": \"{{ ci_ssh_deploy_services[$1] }}\"}" ) 2>/dev/null | grep -o '"ci_ssh_deploy_use_sudo": [a-z]*'; }
[ "$(use_sudo 0)" = '"ci_ssh_deploy_use_sudo": true' ] && [ "$(use_sudo 1)" = '"ci_ssh_deploy_use_sudo": false' ] \
  && ok "sudo only when run_as differs from the account" || bad "ci_ssh_deploy_use_sudo: $(use_sudo 0) / $(use_sudo 1)"
grep -qE 'PRIVATE KEY|BEGIN OPENSSH' -r "$R" && bad "private key material in the role" || ok "no private key material in the role"

echo "-- installed scripts"
for s in ci-deploy-request ci-deploy-run; do
  shellcheck -S style -s bash "$R/files/$s" >"$tmp/sc.out" 2>&1 && ok "shellcheck clean (all severities): $s" || { sed 's/^/    /' "$tmp/sc.out"; bad "shellcheck: $s"; }
done

echo "-- ci-deploy-request (SSH_ORIGINAL_COMMAND)"
REQ="$R/files/ci-deploy-request"
SHA=0123456789abcdef0123456789abcdef01234567
run(){ # <id> <SSH_ORIGINAL_COMMAND> -> out, rc
  out=$(SSH_ORIGINAL_COMMAND="$2" SSH_CLIENT="1.2.3.4 5 6" DRY_RUN=1 CI_DEPLOY_CONF_DIR="$tmp/conf" bash "$REQ" "$1" 2>&1 </dev/null); rc=$?
}
run demo "deploy $SHA"
[ $rc -eq 0 ] && [ "$out" = "DRY_RUN: sudo -n /usr/local/sbin/ci-deploy-run demo $SHA" ] \
  && ok "valid request (run_as root) runs exactly sudo -n ci-deploy-run demo <sha>" || bad "valid request demo: rc=$rc out=$out"
run selfrun "deploy $SHA"
[ $rc -eq 0 ] && [ "$out" = "DRY_RUN: /usr/local/sbin/ci-deploy-run selfrun $SHA" ] \
  && ok "valid request (run_as = account) runs ci-deploy-run without sudo" || bad "valid request selfrun: rc=$rc out=$out"
refuse(){ # <label> <request> [id]
  run "${3-demo}" "$2"
  if [ $rc -eq 64 ] && ! grep -q 'DRY_RUN' <<<"$out"; then ok "refused: $1"; else bad "NOT refused: $1 (rc=$rc out=$out)"; fi
}
refuse "empty command" ""
refuse "no verb" "$SHA"
refuse "wrong verb" "rollback $SHA"
refuse "verb only" "deploy"
refuse "branch name" "deploy main"
refuse "short sha" "deploy ${SHA:0:39}"
refuse "41-char sha" "deploy ${SHA}a"
refuse "uppercase hex" "deploy ${SHA^^}"
refuse "uppercase verb" "DEPLOY $SHA"
refuse "non-hex char" "deploy ${SHA:0:39}g"
refuse "extra argument" "deploy $SHA main"
refuse "trailing space" "deploy $SHA "
refuse "leading space" " deploy $SHA"
refuse "double space" "deploy  $SHA"
refuse "tab separator" $'deploy\t'"$SHA"
refuse "semicolon" "deploy $SHA; id"
refuse "command substitution" "deploy \$(id)$SHA"
refuse "command substitution as sha" "deploy \$(printf %040d 0)"
refuse "backticks" "deploy \`id\`"
refuse "pipe" "deploy $SHA | cat"
refuse "ampersand" "deploy $SHA && id"
refuse "redirect" "deploy $SHA > /etc/passwd"
refuse "newline then command" "deploy $SHA"$'\n'"id"
refuse "newline before sha" $'deploy\n'"$SHA"
refuse "carriage return" "deploy $SHA"$'\r'
refuse "shell invocation" "bash -c 'deploy $SHA'"
refuse "sftp subsystem" "internal-sftp"
refuse "scp" "scp -t /tmp"
refuse "unknown service id" "deploy $SHA" nosuch
refuse "path traversal id" "deploy $SHA" "../conf/demo"
refuse "empty id" "deploy $SHA" ""
out=$(SSH_ORIGINAL_COMMAND="deploy $SHA" DRY_RUN=1 CI_DEPLOY_CONF_DIR="$tmp/conf" bash "$REQ" demo extra 2>&1 </dev/null); rc=$?
[ $rc -eq 64 ] && ok "refused: two forced-command arguments" || bad "two arguments not refused (rc=$rc)"
out=$(env -u SSH_ORIGINAL_COMMAND DRY_RUN=1 CI_DEPLOY_CONF_DIR="$tmp/conf" bash "$REQ" demo 2>&1 </dev/null); rc=$?
[ $rc -eq 64 ] && ok "refused: SSH_ORIGINAL_COMMAND unset (interactive login)" || bad "unset command not refused (rc=$rc)"
# Without DRY_RUN the test conf dir is ignored: /etc/ci-deploy/demo.conf does
# not exist here, so the request is refused before anything runs.
if [ ! -e /etc/ci-deploy/demo.conf ]; then
  out=$(SSH_ORIGINAL_COMMAND="deploy $SHA" CI_DEPLOY_CONF_DIR="$tmp/conf" bash "$REQ" demo 2>&1 </dev/null); rc=$?
  [ $rc -eq 64 ] && ok "CI_DEPLOY_CONF_DIR is ignored without DRY_RUN=1" || bad "CI_DEPLOY_CONF_DIR honoured without DRY_RUN (rc=$rc out=$out)"
fi
# shellcheck source=ansible/roles/ci_ssh_deploy/files/ci-deploy-request
( source "$REQ"; parse_request "deploy $SHA" && [ "$SHA" = 0123456789abcdef0123456789abcdef01234567 ] \
  && ! parse_request "deploy ${SHA}0" ) && ok "sourcing defines parse_request and executes nothing" || bad "parse_request when sourced"

echo "-- ci-deploy-run (offline checks)"
RUN="$R/files/ci-deploy-run"
drun(){ # <args...> -> out, rc
  out=$(DRY_RUN=1 CI_DEPLOY_CONF_DIR="$tmp/conf" CI_DEPLOY_LOCK_DIR="$tmp/lock" bash "$RUN" "$@" 2>&1 </dev/null); rc=$?
}
expect(){ # <label> <rc>
  if [ "$rc" -eq "$2" ] && ! grep -q 'would run' <<<"$out"; then ok "$1 -> $2"; else bad "$1: want $2, got rc=$rc out=$out"; fi
}
drun selfrun "${SHA:0:39}"; expect "short sha" 64
drun selfrun "${SHA^^}"; expect "uppercase sha" 64
drun selfrun "$SHA" extra; expect "extra argument" 64
drun "../conf/selfrun" "$SHA"; expect "path traversal id" 64
drun nosuch "$SHA"; expect "unknown service" 64
sed -e 's/^ID=.*/ID=other/' "$tmp/conf/selfrun.conf" > "$tmp/conf/idmismatch.conf"
drun idmismatch "$SHA"; expect "conf whose ID is another service" 69
sed -e 's/^ID=.*/ID=notoken/' -e "s|^TOKEN_FILE=.*|TOKEN_FILE=$tmp/no-such-token|" "$tmp/conf/selfrun.conf" > "$tmp/conf/notoken.conf"
drun notoken "$SHA"; expect "token file missing (never deploy unverified)" 69
printf '#!/bin/sh\necho ghp_test_token_valid_format\n' > "$tmp/echo-token"; chmod 755 "$tmp/echo-token"
sed -e 's/^ID=.*/ID=bothtoken/' -e "s|^TOKEN_COMMAND=.*|TOKEN_COMMAND=$tmp/echo-token|" "$tmp/conf/selfrun.conf" > "$tmp/conf/bothtoken.conf"
out=$(DRY_RUN=1 CI_DEPLOY_CONF_DIR="$tmp/conf" bash "$RUN" bothtoken "$SHA" 2>&1 </dev/null); rc=$?
expect "conf with TOKEN_FILE and TOKEN_COMMAND" 69
if [ $rc -eq 69 ] && grep -q 'set TOKEN_FILE or TOKEN_COMMAND, not both' <<<"$out"; then ok "bothtoken refuses with the mutual-exclusion error"; else bad "bothtoken did not refuse with the mutual-exclusion error: $out"; fi
sed -e 's/^ID=.*/ID=failcmd/' -e 's/^TOKEN_FILE=.*/TOKEN_FILE=/' -e "s|^TOKEN_COMMAND=.*|TOKEN_COMMAND=/usr/bin/false|" "$tmp/conf/selfrun.conf" > "$tmp/conf/failcmd.conf"
out=$(DRY_RUN=1 CI_DEPLOY_CONF_DIR="$tmp/conf" bash "$RUN" failcmd "$SHA" 2>&1 </dev/null); rc=$?
expect "token command that fails" 69
if [ $rc -eq 69 ] && grep -q 'token command .* failed' <<<"$out"; then ok "failcmd refuses with the token command error"; else bad "failcmd did not refuse with the token command error: $out"; fi
printf '#!/bin/sh\necho "not a token; rm -rf"\n' > "$tmp/junkcmd"; chmod 755 "$tmp/junkcmd"
sed -e 's/^ID=.*/ID=junkcmd/' -e 's/^TOKEN_FILE=.*/TOKEN_FILE=/' -e "s|^TOKEN_COMMAND=.*|TOKEN_COMMAND=$tmp/junkcmd|" "$tmp/conf/selfrun.conf" > "$tmp/conf/junkcmd.conf"
out=$(DRY_RUN=1 CI_DEPLOY_CONF_DIR="$tmp/conf" bash "$RUN" junkcmd "$SHA" 2>&1 </dev/null); rc=$?
expect "token command that prints no usable token" 69
if [ $rc -eq 69 ] && grep -q 'printed no usable token' <<<"$out"; then ok "junkcmd refuses with the no-usable-token error"; else bad "junkcmd did not refuse with the no-usable-token error: $out"; fi
if [ ! -e /etc/ci-deploy/selfrun.conf ]; then
  out=$(CI_DEPLOY_CONF_DIR="$tmp/conf" bash "$RUN" selfrun "$SHA" 2>&1 </dev/null); rc=$?
  expect "CI_DEPLOY_CONF_DIR ignored without DRY_RUN" 64
fi

echo "-- ci-deploy-run against the real GitHub API"
# Commits of THIS repo (metabolomics-us/fiehnlab-slurm-cluster), found with gh api on 2026-12-11:
GREEN=77bf633256cae61921e5afd93ca0ff77159be51e    # on main; ci/woodpecker/push/gates = success
RED=16039022e2ee11908b1b66ccef65219bec678dfa      # on main; ci/woodpecker/push/gates = error
OFFMAIN=b1e320454522eaa852557580aa53a10c849c4478  # head of branch chore/bump-woodpecker-slurm-pin; compare to main: diverged
UNKNOWN=0000000000000000000000000000000000000001  # no such commit: compare -> 404 for a readable repo -> 65
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  ( umask 077; gh auth token > "$tmp/token" ) 2>/dev/null
  if [ ! -s "$tmp/token" ]; then
    bad "gh is authenticated but gh auth token printed nothing"
  else
    leak(){ grep -qF -- "$(cat "$tmp/token")" <<<"$out" && bad "the token appears in the output"; }
    drun selfrun "$GREEN"; leak
    wantl="ci-deploy: DRY_RUN: would run as $me: env DEPLOY_ENV=test GREETING=hello\\ world /usr/bin/true $GREEN"
    if [ $rc -eq 0 ] && grep -qxF -- "$wantl" <<<"$out" && grep -q "is the head of main\|is an ancestor of main" <<<"$out"; then
      ok "green main commit ${GREEN:0:12} -> 0 with the exact DRY_RUN line"
    else bad "green main commit: rc=$rc out=$out"; fi
    drun selfrun "$OFFMAIN"; leak; expect "commit only on a branch (${OFFMAIN:0:12})" 65
    drun selfrun "$RED"; leak; expect "main commit whose gates context is error (${RED:0:12})" 66
    sed -e 's/^ID=.*/ID=nocontext/' -e "s|^CONTEXT=.*|CONTEXT=ci/woodpecker/push/no-such-workflow|" "$tmp/conf/selfrun.conf" > "$tmp/conf/nocontext.conf"
    drun nocontext "$GREEN"; leak; expect "green main commit, context never reported" 66
    drun selfrun "$UNKNOWN"; leak; expect "unknown sha (404 from compare, repo readable)" 65
    # branch: the sha must be on that branch instead of the default one.
    # BRANCHED is the head of OFFMAIN's branch; its parent is an ancestor of it.
    BRANCHED=chore/bump-woodpecker-slurm-pin
    BRANCHED_PARENT=0a2502e974751f225043aa000f901aed0bfe5088  # parent of OFFMAIN; compare to the branch: ahead
    sed -e 's/^ID=.*/ID=onbranch/' -e "s|^BRANCH=.*|BRANCH=$BRANCHED|" -e "s|^CONTEXT=.*|CONTEXT=ci/woodpecker/pr/gates|" \
      "$tmp/conf/selfrun.conf" > "$tmp/conf/onbranch.conf"
    drun onbranch "$OFFMAIN"; leak
    if [ $rc -eq 0 ] && grep -q "is the head of $BRANCHED" <<<"$out"; then ok "branch: head of the configured branch -> 0"
    else bad "branch head: rc=$rc out=$out"; fi
    drun onbranch "$BRANCHED_PARENT"; leak
    if [ $rc -eq 0 ] || [ $rc -eq 66 ]; then
      grep -q "is an ancestor of $BRANCHED" <<<"$out" && ok "branch: ancestor of the configured branch passes the branch check" \
        || bad "branch ancestor: rc=$rc out=$out"
    else bad "branch ancestor: rc=$rc out=$out"; fi
    drun onbranch "$GREEN"; leak; expect "branch: a main commit not on the configured branch" 65
    printf 'ghp_notarealtoken000000000000000000000000\n' > "$tmp/badtoken"; chmod 600 "$tmp/badtoken"
    sed -e 's/^ID=.*/ID=badtoken/' -e "s|^TOKEN_FILE=.*|TOKEN_FILE=$tmp/badtoken|" "$tmp/conf/selfrun.conf" > "$tmp/conf/badtoken.conf"
    drun badtoken "$GREEN"; expect "rejected token (GitHub 401)" 69
    # TOKEN_COMMAND: the token comes from a command's stdout (here: gh's own
    # token, a real credential), with the same verification after it.
    printf '#!/bin/sh\nexec gh auth token\n' > "$tmp/ghcmd"; chmod 755 "$tmp/ghcmd"
    sed -e 's/^ID=.*/ID=tokcmd/' -e 's/^TOKEN_FILE=.*/TOKEN_FILE=/' -e "s|^TOKEN_COMMAND=.*|TOKEN_COMMAND=$tmp/ghcmd|" "$tmp/conf/selfrun.conf" > "$tmp/conf/tokcmd.conf"
    drun tokcmd "$GREEN"; leak
    if [ $rc -eq 0 ] && grep -q "would run as $me" <<<"$out"; then ok "token from TOKEN_COMMAND: green main commit -> 0"; else bad "TOKEN_COMMAND: rc=$rc out=$out"; fi
    drun tokcmd "$RED"; leak; expect "token from TOKEN_COMMAND: red context" 66
    sed -e 's/^ID=.*/ID=otherrepo/' -e "s|^REPO=.*|REPO=metabolomics-us/no-such-repo-ci-deploy-test|" "$tmp/conf/selfrun.conf" > "$tmp/conf/otherrepo.conf"
    drun otherrepo "$GREEN"; leak; expect "repo the token cannot read" 69
    # Queueing: hold the service's lock, the run waits LOCK_WAIT (2s) and gives up.
    # exec: the holder IS the sleep, so killing it releases the lock.
    ( exec 8>"$tmp/lock/selfrun.lock"; flock 8; exec sleep 60 ) & lockpid=$!
    for _ in $(seq 50); do flock -n "$tmp/lock/selfrun.lock" true 2>/dev/null || break; sleep 0.1; done
    start=$SECONDS; drun selfrun "$GREEN"; leak
    if [ $rc -eq 67 ] && grep -q 'waiting up to 2s' <<<"$out" && [ $((SECONDS - start)) -ge 2 ]; then
      ok "held lock: waits LOCK_WAIT, then -> 67"; else bad "lock timeout: rc=$rc out=$out"; fi
    kill "$lockpid" 2>/dev/null; wait "$lockpid" 2>/dev/null; lockpid=
    drun selfrun "$GREEN"; [ $rc -eq 0 ] && ok "lock released: the queued deploy proceeds" || bad "after release: rc=$rc out=$out"
  fi
else
  echo "  SKIP: gh not installed or not authenticated; real GitHub verification not exercised here"
fi

echo "-- Woodpecker step template"
EX="$ROOT/docs/deploy-over-ssh/woodpecker-deploy.example.yaml"
MD="$ROOT/docs/deploy-over-ssh/woodpecker-step.md"
awk '/^```yaml$/{f=1;next} /^```$/{if(f){exit}} f' "$MD" > "$tmp/md.yaml"
cmp -s "$tmp/md.yaml" "$EX" && ok "woodpecker-step.md shows exactly woodpecker-deploy.example.yaml" || bad "woodpecker-step.md and the example file differ"
grep -q 'from_secret: example_deploy_ssh_key' "$EX" && grep -q 'StrictHostKeyChecking=yes' "$EX" && grep -q 'deploy "$${CI_COMMIT_SHA}"' "$EX" \
  && ok "template: key from a secret, pinned host key, deploy <sha>" || bad "template content"
grep -q 'egress: whiteale' "$MD" && grep -q 'fry:2201' "$MD" \
  && ok "woodpecker-step.md tells exec-backend workflows to ask for egress: whiteale (hive cannot reach fry's forwards)" \
  || bad "woodpecker-step.md must document the egress: whiteale label"
cat > "$tmp/when.yml" <<EOF
- hosts: localhost
  gather_facts: false
  vars:
    wp: "{{ lookup('file', '$EX') | from_yaml }}"
    want: [{event: push, branch: main}]
  tasks:
    - name: Workflow and its last step run on push to main only
      ansible.builtin.assert:
        that:
          - wp.when == want
          - (wp.steps | last).when == want
          - (wp.steps | last).name == 'deploy'
          - wp.depends_on | length > 0
EOF
( cd "$tmp" && ansible-playbook -i localhost, -c local "$tmp/when.yml" ) >"$tmp/when.out" 2>&1 \
  && ok "template: push to main only (workflow and last step), depends_on set" || { sed 's/^/    /' "$tmp/when.out"; bad "template when:/depends_on"; }
if command -v woodpecker-cli >/dev/null 2>&1; then
  mkdir -p "$tmp/wp/.woodpecker"; cp "$EX" "$tmp/wp/.woodpecker/deploy.yaml"
  ( cd "$tmp/wp" && woodpecker-cli lint .woodpecker/deploy.yaml ) >"$tmp/wp.out" 2>&1 \
    && ok "woodpecker-cli lint ($(woodpecker-cli --version 2>/dev/null | awk '{print $NF}'))" || { sed 's/^/    /' "$tmp/wp.out"; bad "woodpecker-cli lint"; }
else
  echo "  WARN: woodpecker-cli not installed; template not linted"
fi

[ $fail -eq 0 ] && echo "test-ci-ssh-deploy.sh: ok" || { echo "test-ci-ssh-deploy.sh: FAILED"; exit 1; }
