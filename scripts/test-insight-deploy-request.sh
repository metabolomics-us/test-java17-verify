#!/usr/bin/env bash
# test-insight-deploy-request.sh -- the insight-service auto-deploy trigger.
# Renders the REAL templates of roles/insight_deploy with the real role
# defaults (ansible, no mocks), shellchecks the rendered request script, and
# runs it as a real bash process with SSH_ORIGINAL_COMMAND set and DRY_RUN=1
# (the final `exec sudo` is replaced by a printed line) against one valid and
# many hostile requests. Also checks the sudoers drop-in (visudo -cf when
# available) and the authorized_keys line the role builds.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
R="$ROOT/ansible/roles/insight_deploy"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

for tool in ansible shellcheck; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    if [ "${STRICT_TOOLS:-0}" = 1 ]; then echo "FAIL: $tool missing (STRICT_TOOLS=1)"; exit 1; fi
    echo "SKIP: $tool not installed"; exit 0
  fi
done
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
: > "$tmp/ansible.cfg"
render(){ # <template> <dest>
  ( cd "$tmp" && ANSIBLE_CONFIG="$tmp/ansible.cfg" ansible -i localhost, localhost -c local \
      -e ansible_become=false -m ansible.builtin.template \
      -a "src=$R/templates/$1 dest=$2" -e "@$R/defaults/main.yml" ) >"$tmp/render.err" 2>&1 \
    || { sed 's/^/    render: /' "$tmp/render.err" >&2; return 1; }
}
render insight-deploy-request.j2 "$tmp/request.sh" && ok "request script renders" || bad "request script does not render"
render insight-deploy-sudoers.j2 "$tmp/sudoers" && ok "sudoers drop-in renders" || bad "sudoers drop-in does not render"
render insight-deploy.j2 "$tmp/deploy.sh" && ok "insight-deploy still renders" || bad "insight-deploy does not render"

# The request script is new code: held to every severity. (insight-deploy.j2 is
# older and is not shellchecked here.)
shellcheck -S style -s bash "$tmp/request.sh" >"$tmp/sc.out" 2>&1 \
  && ok "shellcheck clean (all severities): request script" || { sed 's/^/    /' "$tmp/sc.out"; bad "shellcheck: request script"; }
bash -n "$tmp/request.sh" && ok "bash -n request script" || bad "bash -n request script"

SHA=0123456789abcdef0123456789abcdef01234567
run(){ # <SSH_ORIGINAL_COMMAND> -> sets out, rc; stdin closed, real bash
  out=$(SSH_ORIGINAL_COMMAND="$1" SSH_CLIENT="1.2.3.4 5 6" DRY_RUN=1 bash "$tmp/request.sh" 2>&1 </dev/null); rc=$?
}
run "deploy $SHA"
[ $rc -eq 0 ] && [ "$out" = "DRY_RUN: sudo -n /usr/local/sbin/insight-deploy --tip $SHA" ] \
  && ok "valid 'deploy <sha>' runs exactly sudo insight-deploy --tip <sha>" || bad "valid request: rc=$rc out=$out"

refuse(){ # <label> <request>
  run "$2"
  if [ $rc -eq 64 ] && ! grep -q 'DRY_RUN' <<<"$out"; then ok "refused: $1"; else bad "NOT refused: $1 (rc=$rc out=$out)"; fi
}
refuse "empty command" ""
refuse "no verb" "$SHA"
refuse "wrong verb" "rollback $SHA"
refuse "branch name" "deploy main"
refuse "--rollback" "deploy --rollback"
refuse "--status" "--status"
refuse "short sha" "deploy ${SHA:0:39}"
refuse "41-char sha" "deploy ${SHA}a"
refuse "uppercase hex" "deploy ${SHA^^}"
refuse "non-hex char" "deploy ${SHA:0:39}g"
refuse "trailing argument" "deploy $SHA main"
refuse "trailing space" "deploy $SHA "
refuse "leading space" " deploy $SHA"
refuse "double space" "deploy  $SHA"
refuse "tab separator" $'deploy\t'"$SHA"
refuse "semicolon" "deploy $SHA; id"
refuse "command substitution" "deploy \$(id)$SHA"
refuse "backticks" "deploy \`id\`"
refuse "pipe" "deploy $SHA | cat"
refuse "ampersand" "deploy $SHA && id"
refuse "redirect" "deploy $SHA > /etc/passwd"
refuse "newline then command" "deploy $SHA"$'\n'"id"
refuse "newline before sha" $'deploy\n'"$SHA"
refuse "embedded NUL-ish escape" 'deploy \x00'"$SHA"
refuse "shell invocation" "bash -c 'deploy $SHA'"
refuse "sftp" "internal-sftp"
refuse "absolute path" "/usr/local/sbin/insight-deploy $SHA"

# SSH_ORIGINAL_COMMAND unset altogether (interactive login attempt).
out=$(env -u SSH_ORIGINAL_COMMAND DRY_RUN=1 bash "$tmp/request.sh" 2>&1 </dev/null); rc=$?
[ $rc -eq 64 ] && ok "refused: SSH_ORIGINAL_COMMAND unset" || bad "unset command not refused (rc=$rc)"

# A sourced script has a callable validator and runs nothing.
( source "$tmp/request.sh"; parse_request "deploy $SHA" && [ "$SHA" = 0123456789abcdef0123456789abcdef01234567 ] \
  && ! parse_request "deploy ${SHA}0" ) && ok "sourcing defines parse_request and executes nothing" || bad "parse_request when sourced"

# sudoers: exactly one command, 40 single-character hex classes, no wildcard.
line=$(grep -v '^#' "$tmp/sudoers")
want="insight-deploy-ci ALL=(root) NOPASSWD: /usr/local/sbin/insight-deploy --tip $(printf '[0-9a-f]%.0s' $(seq 40))"
[ "$line" = "$want" ] && ok "sudoers allows exactly insight-deploy --tip + 40 hex classes" || bad "sudoers line: $line"
grep -q '[*?]' <<<"$line" && bad "sudoers line contains a wildcard" || ok "sudoers line has no * or ?"
if command -v visudo >/dev/null 2>&1; then
  visudo -cf "$tmp/sudoers" >/dev/null 2>&1 && ok "visudo -cf accepts the drop-in" || bad "visudo -cf rejects the drop-in"
else
  echo "  WARN: visudo not installed; sudoers syntax not machine-checked"
fi

# authorized_keys: restricted, from-limited, forced command, public half only,
# in a ROOT-OWNED file outside the account's home (the account must not be
# able to add a key of its own).
render insight-deploy-ci-authorized-keys.j2 "$tmp/ak" && ok "authorized_keys renders" || bad "authorized_keys does not render"
[ "$(grep -c . "$tmp/ak")" = 1 ] && grep -qE '^restrict,from="[0-9./]+(,[0-9./]+)*",command="/usr/local/bin/insight-deploy-request" ssh-ed25519 AAAA[A-Za-z0-9+/=]* ' "$tmp/ak" \
  && ok "authorized_keys is one restrict,from,command line" || bad "authorized_keys line"
tasks="$R/tasks/main.yml"
grep -q '^insight_deploy_authorized_keys: "/etc/ssh/' "$R/defaults/main.yml" && ok "key file lives under /etc/ssh" || bad "key file not under /etc/ssh"
grep -q 'ansible.posix.authorized_key' "$tasks" && bad "role still writes the account-owned authorized_keys" || ok "no account-owned authorized_keys"
grep -A5 'ssh for the deploy account' "$tasks" | grep -q 'owner: root' && ok "home .ssh is root-owned" || bad "home .ssh is account-owned"

# The sshd drop-in: only the deploy account reads the root-owned file, and the
# Match block must not run on into the drop-ins after it (99-hardening).
render sshd-insight-deploy-ci.conf.j2 "$tmp/50-insight.conf" && ok "sshd drop-in renders" || bad "sshd drop-in does not render"
if [ -x /usr/sbin/sshd ] && command -v ssh-keygen >/dev/null; then
  mkdir -p "$tmp/sshd.d"; cp "$tmp/50-insight.conf" "$tmp/sshd.d/"
  printf 'PasswordAuthentication no\nMatch Address 192.168.5.0/24\n    PasswordAuthentication yes\n' > "$tmp/sshd.d/99-hardening.conf"
  ssh-keygen -q -t ed25519 -N '' -f "$tmp/hostkey"
  printf 'Include %s/sshd.d/*.conf\nHostKey %s/hostkey\nAuthorizedKeysFile .ssh/authorized_keys\nMaxSessions 7\n' "$tmp" "$tmp" > "$tmp/sshd_config"
  T(){ /usr/sbin/sshd -T -f "$tmp/sshd_config" -C "user=$1,host=x,addr=$2" 2>"$tmp/sshdT.err" | grep -i "^$3 "; }
  /usr/sbin/sshd -t -f "$tmp/sshd_config" 2>"$tmp/sshdT.err" && ok "sshd -t accepts the drop-in" || { sed 's/^/    sshd: /' "$tmp/sshdT.err"; bad "sshd -t rejects the drop-in"; }
  [ "$(T insight-deploy-ci 169.237.233.10 authorizedkeysfile)" = "authorizedkeysfile /etc/ssh/authorized_keys.d/insight-deploy-ci" ] \
    && ok "deploy account reads the root-owned key file" || bad "deploy account key file: $(T insight-deploy-ci 169.237.233.10 authorizedkeysfile)"
  [ "$(T gw 169.237.233.10 authorizedkeysfile)" = "authorizedkeysfile .ssh/authorized_keys" ] \
    && ok "other users keep .ssh/authorized_keys" || bad "other users' key file changed"
  [ "$(T gw 192.168.5.9 passwordauthentication)" = "passwordauthentication yes" ] && [ "$(T gw 169.237.233.10 passwordauthentication)" = "passwordauthentication no" ] \
    && ok "99-hardening's zone Match still applies as before" || bad "drop-in changed 99-hardening's Match behaviour"
  [ "$(T gw 169.237.233.10 maxsessions)" = "maxsessions 7" ] && ok "main config after the drop-ins stays global" || bad "a Match leaked into the main config"
else
  echo "  WARN: sshd not installed; drop-in semantics not machine-checked"
fi
grep -q '^insight_deploy_ci_pubkey: "ssh-ed25519 AAAA[A-Za-z0-9+/=]* woodpecker insight-service deploy"$' "$R/defaults/main.yml" \
  && ok "CI public key present in defaults" || bad "CI public key missing"
grep -qE 'PRIVATE KEY|BEGIN OPENSSH' -r "$R" && bad "private key material in the role" || ok "no private key material in the role"
grep -qE '^insight_deploy_from: "[0-9./]+(,[0-9./]+)*"$' "$R/defaults/main.yml" && ok "insight_deploy_from is a comma-separated CIDR list" || bad "insight_deploy_from"

# --tip: the root script must refuse any sha that is not the origin/main tip.
render insight-deploy.j2 "$tmp/deploy" && bash -n "$tmp/deploy" && ok "insight-deploy renders and parses" || bad "insight-deploy does not render/parse"
grep -q 'origin/main^{commit})' "$tmp/deploy" && grep -q '\$sha == "\$tip"' "$tmp/deploy" \
  && ok "--tip compares the sha with the origin/main tip" || bad "--tip tip comparison missing"
grep -q 'tip_only' "$tmp/deploy" && grep -q 'if \[\[ \$tip_only == 1 \]\]' "$tmp/deploy" && ok "--tip gate is conditional on the flag" || bad "--tip gate missing"

# prune must not fail when there is nothing to prune (grep -v exits 1 under pipefail).
grep -q '{ grep -Ev "\$keep_re" || true; }' "$tmp/deploy" && ok "prune tolerates an empty candidate list" || bad "prune can exit 1 when nothing is prunable"
( set -o pipefail; printf 'aaa\nbbb\n' | { grep -Ev '^(aaa|bbb)$' || true; } | tail -n +4 | while read -r _; do :; done ) \
  && ok "pipefail-safe prune pipeline returns 0 on an empty list" || bad "prune pipeline returns non-zero"

[ $fail -eq 0 ] && echo "test-insight-deploy-request.sh: ok" || { echo "test-insight-deploy-request.sh: FAILED"; exit 1; }
