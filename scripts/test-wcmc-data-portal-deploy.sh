#!/usr/bin/env bash
# test-wcmc-data-portal-deploy.sh -- roles/wcmc_data_portal_deploy: production
# deploys of metabolomics-us/wcmc-data-portal from CI over SSH.
#
# No mocks, no fake API server:
#  * the role's REAL templates render with its defaults and vars (ansible
#    -m template), and the conf round-trips through the shell;
#  * ci_ssh_deploy's own validation and templates run on this role's service
#    entry (vars/main.yml): branch deploy, push CI context, from=, forced command;
#  * the deploy command passes shellcheck and runs as a real bash process for
#    its refusals;
#  * with the herdr-engineering GitHub App key on this machine
#    (WCMC_GITHUB_APP_KEY, default ~/.config/herdr-engineering/github-app/
#    github-app.pem), the token command mints a REAL installation token and the
#    deploy command runs in DRY_RUN=1 with it against the real GitHub API and
#    repository (an already-deployed commit, a superseded one, an unknown one,
#    the head of deploy with a real git fetch and image detection). Skipped with
#    a message where the key is absent, e.g. on the CI agents.
# Minted tokens are never printed (the output is checked for them).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
R="$ROOT/ansible/roles/wcmc_data_portal_deploy"
C="$ROOT/ansible/roles/ci_ssh_deploy"
CMD="$R/files/wcmc-data-portal-deploy"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

for tool in ansible ansible-playbook shellcheck git python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    if [ "${STRICT_TOOLS:-0}" = 1 ]; then echo "FAIL: $tool missing (STRICT_TOOLS=1)"; exit 1; fi
    echo "SKIP: $tool not installed"; exit 0
  fi
done
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/ansible.cfg" <<EOF
[defaults]
roles_path = $ROOT/ansible/roles
collections_path = $ROOT/ansible/.ansible/collections:$HOME/.ansible/collections:/usr/share/ansible/collections
EOF
export ANSIBLE_CONFIG="$tmp/ansible.cfg"
VARS=(-e "@$R/defaults/main.yml" -e "@$R/vars/main.yml" -e "@$C/defaults/main.yml" -e "@$C/vars/main.yml")
render(){ # <template path> <dest> [extra -e json]
  ( cd "$tmp" && ansible -i localhost, localhost -c local -e ansible_become=false \
      -m ansible.builtin.template -a "src=$1 dest=$2" "${VARS[@]}" \
      -e "{\"ci_ssh_deploy_svc\": \"{{ wcmc_data_portal_deploy_ci_services[0] }}\"}" ${3:+-e "$3"} ) >"$tmp/render.err" 2>&1 \
    || { sed 's/^/    render: /' "$tmp/render.err" >&2; return 1; }
}

echo "-- role templates"
render "$R/templates/deploy.conf.j2" "$tmp/deploy.conf" && ok "deploy.conf renders" || bad "deploy.conf does not render"
bash -n "$tmp/deploy.conf" && ok "deploy.conf is valid shell" || bad "deploy.conf is not valid shell"
( set -eu; . "$tmp/deploy.conf"
  [ "$REPO" = metabolomics-us/wcmc-data-portal ] && [ "$BRANCH" = deploy ] \
  && [ "$PRODUCTION_BUCKET" = wcmc-data-portal-production ] && [ "$PORTALS_BUCKET" = wcmc-data-portal-portals-production ] \
  && [ "$CLOUDFRONT_DISTRIBUTION_ID" = E2VZH9BOWKVOU ] && [ "$AWS_REGION" = us-west-2 ] \
  && [ "$AWS_CLI_IMAGE" = amazon/aws-cli:2.31.39 ] \
  && [ "$TOKEN_COMMAND" = /usr/local/sbin/wcmc-data-portal-github-token ] && [ "$GITHUB_APP_ID" = 5532935 ] \
  && [ "$GITHUB_APP_KEY_FILE" = /root/.config/herdr-engineering/secrets/WCMC_DATA_PORTAL_DEPLOY_GITHUB_APP_KEY.pem ] \
  && [ "$AWS_CREDENTIALS_FILE" = /root/.config/herdr-engineering/secrets/WCMC_DATA_PORTAL_DEPLOY_AWS_CREDENTIALS ] \
  && [ "$STATE_DIR" = /var/lib/wcmc-data-portal-deploy ] && [ "$GATE_TIMEOUT" = 2700 ] && [ "$LOCK_WAIT" = 3600 ] ) \
  && ok "deploy.conf values are the old deploy.yml's upload values and the role's paths" || bad "deploy.conf values: $(cat "$tmp/deploy.conf")"
keys=$(sed -n 's/^\([A-Z_]*\)=.*/\1/p' "$tmp/deploy.conf" | sort | tr '\n' ' ')
[ "$keys" = "AWS_CLI_IMAGE AWS_CREDENTIALS_FILE AWS_REGION BRANCH CLOUDFRONT_DISTRIBUTION_ID GATE_TIMEOUT GITHUB_APP_ID GITHUB_APP_KEY_FILE LOCK_WAIT PORTALS_BUCKET PRODUCTION_BUCKET REPO STATE_DIR TOKEN_COMMAND " ] \
  && ok "deploy.conf holds exactly the expected keys (no secret values, only paths to them)" || bad "deploy.conf keys: $keys"
render "$R/templates/aws-credentials.j2" "$tmp/aws-credentials" \
  '{"wcmc_data_portal_deploy_aws_access_key_id":"AKIAEXAMPLEEXAMPLE00","wcmc_data_portal_deploy_aws_secret_access_key":"exampleSecretValue/With+Chars"}' \
  && ok "aws credentials template renders" || bad "aws credentials template does not render"
# The same two checks the deploy command makes before it builds anything.
grep -q '^aws_access_key_id *= *[A-Z0-9]' "$tmp/aws-credentials" && grep -q '^aws_secret_access_key *= *[^ ]' "$tmp/aws-credentials" \
  && grep -qx '\[default\]' "$tmp/aws-credentials" \
  && ok "credentials file is an AWS shared-credentials [default] profile the deploy command accepts" || bad "credentials file: $(cat "$tmp/aws-credentials")"
for k in vault_wcmc_data_portal_deploy_aws_access_key_id \
         vault_wcmc_data_portal_deploy_aws_secret_access_key vault_wcmc_data_portal_deploy_ci_ssh_key; do
  grep -q "^$k:" "$ROOT/ansible/group_vars/all/vault.yml.example" && ok "vault.yml.example documents $k" || bad "vault.yml.example lacks $k"
done
grep -rq 'github_token' "$R" "$ROOT/ansible/group_vars/all/vault.yml.example" \
  && grep -rn 'vault_wcmc_data_portal_deploy_github_token' "$R" "$ROOT/ansible/group_vars/all/vault.yml.example" >/dev/null \
  && bad "a long-lived GitHub token is still referenced" || ok "no long-lived GitHub token (vault_wcmc_data_portal_deploy_github_token gone)"
grep -q 'remote_src: true' "$R/tasks/main.yml" && grep -q 'wcmc_data_portal_deploy_github_app_key_src' "$R/tasks/main.yml" \
  && ok "the App key is copied on the head (remote_src), not through the controller" || bad "App key copy is not remote_src"
grep -q 'role: wcmc_data_portal_deploy' "$ROOT/ansible/site.yml" && ok "site.yml applies the role" || bad "site.yml does not apply the role"
grep -qE 'BEGIN [A-Z ]*PRIVATE KEY' -r "$R" && bad "private key material in the role" || ok "no private key material in the role"

echo "-- the ci_ssh_deploy entry"
cat > "$tmp/validate.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  tasks:
    - name: Run ci_ssh_deploy's validation on this role's entry
      ansible.builtin.include_role:
        name: ci_ssh_deploy
        tasks_from: validate.yml
      vars:
        ci_ssh_deploy_services: "{{ wcmc_data_portal_deploy_ci_services }}"
EOF
( cd "$tmp" && ansible-playbook -i localhost, -c local "$tmp/validate.yml" "${VARS[@]}" ) >"$tmp/val.out" 2>&1 \
  && ok "ci_ssh_deploy validation accepts the entry" || { sed 's/^/    /' "$tmp/val.out"; bad "ci_ssh_deploy validation rejects the entry"; }
render "$C/templates/ci-deploy.conf.j2" "$tmp/ci.conf" && ok "ci-deploy conf renders" || bad "ci-deploy conf does not render"
( set -eu; . "$tmp/ci.conf"
  [ "$ID" = wcmc-data-portal ] && [ "$REPO" = metabolomics-us/wcmc-data-portal ] && [ "$BRANCH" = deploy ] \
  && [ "$CONTEXT" = ci/woodpecker/push/ci ] && [ "$RUN_AS" = root ] && [ "$COMMAND" = /usr/local/sbin/wcmc-data-portal-deploy ] \
  && [ "$LOCK_WAIT" = 3600 ] && [ -z "$TOKEN_FILE" ] && [ "$TOKEN_COMMAND" = /usr/local/sbin/wcmc-data-portal-github-token ] ) \
  && ok "ci-deploy conf: branch deploy, context ci/woodpecker/push/ci, App token command, runs the deploy command as root" || bad "ci-deploy conf: $(cat "$tmp/ci.conf")"
render "$C/templates/authorized-key.j2" "$tmp/ak" && ok "authorized key renders" || bad "authorized key does not render"
pub=$(sed -n 's/^wcmc_data_portal_deploy_ci_pubkey: "\(.*\)"$/\1/p' "$R/defaults/main.yml")
want="restrict,from=\"192.168.5.0/24,169.237.233.0/24,128.120.143.36/32\",command=\"/usr/local/bin/ci-deploy-request wcmc-data-portal\" $pub"
[ -n "$pub" ] && [ "$(cat "$tmp/ak")" = "$want" ] \
  && ok "key: restrict, from= fabric + hive + 128.120.143.36, forced ci-deploy-request wcmc-data-portal" || bad "key line: $(cat "$tmp/ak")"
ssh-keygen -l -f <(printf '%s\n' "$pub") >/dev/null 2>&1 && ok "the CI public key parses" || bad "the CI public key does not parse"
render "$C/templates/ci-deploy-sudoers.j2" "$tmp/sudoers" || bad "sudoers does not render"
[ "$(grep -v '^#' "$tmp/sudoers")" = "wcmc-data-portal-deploy ALL=(root) NOPASSWD: /usr/local/sbin/ci-deploy-run wcmc-data-portal $(printf '[0-9a-f]%.0s' $(seq 40))" ] \
  && ok "sudoers: account wcmc-data-portal-deploy may run only ci-deploy-run wcmc-data-portal <40 hex>" || bad "sudoers: $(cat "$tmp/sudoers")"
grep -q 'id: wcmc_data_portal' "$ROOT/ansible/roles/woodpecker_deploy_repos/defaults/main.yml" \
  && grep -q 'value_var: vault_wcmc_data_portal_deploy_ci_ssh_key' "$ROOT/ansible/roles/woodpecker_deploy_repos/defaults/main.yml" \
  && ok "woodpecker_deploy_repos creates wcmc_data_portal_deploy_ssh_key from the vault" || bad "woodpecker_deploy_repos entry missing"

echo "-- deploy command"
TOK="$R/files/wcmc-data-portal-github-token"
for f in "$CMD" "$TOK"; do
  shellcheck -S style -s bash "$f" >"$tmp/sc.out" 2>&1 && ok "shellcheck clean (all severities): ${f##*/}" || { sed 's/^/    /' "$tmp/sc.out"; bad "shellcheck ${f##*/}"; }
done
SHA=0123456789abcdef0123456789abcdef01234567
mkdir -p "$tmp/state"
APPKEY=${WCMC_GITHUB_APP_KEY:-$HOME/.config/herdr-engineering/github-app/github-app.pem}
sed -e "s|^STATE_DIR=.*|STATE_DIR=$tmp/state|" -e "s|^TOKEN_COMMAND=.*|TOKEN_COMMAND=$TOK|" \
    -e "s|^GITHUB_APP_KEY_FILE=.*|GITHUB_APP_KEY_FILE=$APPKEY|" \
    -e "s|^AWS_CREDENTIALS_FILE=.*|AWS_CREDENTIALS_FILE=$tmp/aws-credentials|" -e 's|^LOCK_WAIT=.*|LOCK_WAIT=2|' \
    "$tmp/deploy.conf" > "$tmp/test.conf"
drun(){ out=$(DRY_RUN=1 WCMC_DEPLOY_CONF="${CONF:-$tmp/test.conf}" bash "$CMD" "$@" 2>&1 </dev/null); rc=$?; }
expect(){ # <label> <rc> [<pattern>]
  if [ "$rc" -eq "$2" ] && { [ -z "${3:-}" ] || grep -q -- "$3" <<<"$out"; } && ! grep -q 'would run' <<<"$out"; then ok "$1 -> $2"
  else bad "$1: want $2${3:+ ($3)}, got rc=$rc out=$out"; fi
}
drun; expect "no argument" 64
drun "${SHA:0:39}"; expect "short sha" 64
drun "${SHA^^}"; expect "uppercase sha" 64
drun "$SHA" extra; expect "two arguments" 64
drun "$SHA; id"; expect "shell metacharacters" 64
CONF=$tmp/nope.conf drun "$SHA"; expect "no configuration" 69 "no configuration"
sed 's|^BRANCH=.*|BRANCH="a b"|' "$tmp/test.conf" > "$tmp/badbranch.conf"
CONF=$tmp/badbranch.conf drun "$SHA"; expect "conf with a bad BRANCH" 69 "bad BRANCH"
sed 's|^REPO=.*|REPO="o/r;id"|' "$tmp/test.conf" > "$tmp/badrepo.conf"
CONF=$tmp/badrepo.conf drun "$SHA"; expect "conf with a bad REPO" 69 "bad REPO"
sed 's|^AWS_CLI_IMAGE=.*|AWS_CLI_IMAGE="x y"|' "$tmp/test.conf" > "$tmp/badimg.conf"
CONF=$tmp/badimg.conf drun "$SHA"; expect "conf with a bad AWS_CLI_IMAGE" 69 "bad AWS_CLI_IMAGE"
sed "s|^GITHUB_APP_KEY_FILE=.*|GITHUB_APP_KEY_FILE=$tmp/no-such-key.pem|" "$tmp/test.conf" > "$tmp/nokey.conf"
CONF=$tmp/nokey.conf drun "$SHA"; expect "App key missing (never deploy unverified)" 69 "could not mint"
grep -q 'is not readable' <<<"$out" && ok "the token command says the App key is not readable" || bad "token command error: $out"
tout=$(DRY_RUN=1 WCMC_DEPLOY_CONF="$tmp/nokey.conf" bash "$TOK" 2>/dev/null); trc=$?
[ $trc -eq 69 ] && [ -z "$tout" ] && ok "token command without a key -> 69 and prints nothing on stdout" || bad "token command no key: rc=$trc"
if [ ! -e /etc/wcmc-data-portal-deploy/deploy.conf ]; then
  out=$(WCMC_DEPLOY_CONF="$tmp/test.conf" bash "$CMD" "$SHA" 2>&1 </dev/null); rc=$?
  expect "WCMC_DEPLOY_CONF is ignored without a test mode" 69 "/etc/wcmc-data-portal-deploy/deploy.conf"
fi

echo "-- deploy command against the real GitHub API (DRY_RUN=1)"
REPO=metabolomics-us/wcmc-data-portal
DEPLOYED=5a85a2db3fbb5aa2166b9f0f7f0a50649939749c    # tagged deploy-20261204-0256-5a85a2d
ANCESTOR=0b48041cb33260746080ec61a525549197d97aa0    # on deploy (parent of the #54 merge), never tagged
UNKNOWN=1111111111111111111111111111111111111111
if [ -r "$APPKEY" ]; then
  # A real installation token, minted exactly as the deploy does. Kept in a
  # 0600 file only to check that no output contains it.
  ( umask 077; DRY_RUN=1 WCMC_DEPLOY_CONF="$tmp/test.conf" bash "$TOK" > "$tmp/token" ); trc=$?
  if [ $trc -eq 0 ] && grep -qE '^ghs_[A-Za-z0-9_.-]+$' "$tmp/token"; then ok "minted a GitHub App installation token (ghs_..., not printed)"
  else bad "token mint failed (rc=$trc)"; fi
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$(cat "$tmp/token")" | curl -sS -K - -o /dev/null -w '%{http_code}' \
    -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/$REPO/branches/deploy")
  [ "$code" = 200 ] && ok "the minted token reads the deploy branch (HTTP 200)" || bad "minted token: GET branches/deploy -> $code"
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$(cat "$tmp/token")" | curl -sS -K - -o /dev/null -w '%{http_code}' \
    -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/metabolomics-us/fiehnlab-slurm-cluster")
  [ "$code" = 404 ] && ok "the minted token is narrowed to wcmc-data-portal (another repo: 404)" || bad "minted token reaches another repo: $code"
  leak(){ grep -qF -- "$(cat "$tmp/token")" <<<"$out" && bad "the token appears in the output"; }
  drun "$DEPLOYED"; leak; expect "commit carrying a deploy- tag" 0 "already deployed: $DEPLOYED carries deploy-20261204-0256-5a85a2d"
  drun "$ANCESTOR"; leak; expect "older commit of deploy" 0 "superseded: deploy has moved on"
  drun "$UNKNOWN"; leak; expect "unknown sha" 65 "is not a commit of"
  tip=$(printf 'header = "Authorization: Bearer %s"\n' "$(cat "$tmp/token")" | curl -sS -K - "https://api.github.com/repos/$REPO/branches/deploy" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["commit"]["sha"])')
  drun "$tip"; leak
  if grep -q 'already deployed' <<<"$out"; then
    [ $rc -eq 0 ] && ok "head of deploy ${tip:0:12} is already deployed -> 0" || bad "tip: rc=$rc out=$out"
  elif [ $rc -eq 0 ] && grep -q "fetched $tip" <<<"$out" \
      && grep -q 'gate image (from the commit.s .woodpecker/ci.yml): mcr.microsoft.com/playwright:v[0-9.]*-noble' <<<"$out" \
      && grep -q 'DRY_RUN: would run: docker run --rm --name wcmc-data-portal-gates-' <<<"$out" \
      && grep -q 'npm\\ run\\ test:e2e\|npm run test:e2e' <<<"$out" \
      && grep -q "s3 sync /dist/site s3://wcmc-data-portal-production/ --delete" <<<"$out" \
      && grep -q "cloudfront create-invalidation --distribution-id E2VZH9BOWKVOU" <<<"$out" \
      && grep -q "DRY_RUN: would tag $tip deploy-[0-9]\{8\}-[0-9]\{4\}-${tip:0:7}" <<<"$out"; then
    ok "head of deploy ${tip:0:12}: real fetch, image from ci.yml, gates, upload, invalidation and tag planned"
  else bad "head of deploy: rc=$rc out=$out"; fi
  left=$(find "$tmp/state" -mindepth 1 -maxdepth 1 ! -name '*.lock')
  [ -z "$left" ] && ok "build directories are removed after the run" || bad "left behind: $left"
else
  echo "  SKIP: no GitHub App key at $APPKEY; real token mint and GitHub checks not exercised here"
fi

[ $fail -eq 0 ] && echo "test-wcmc-data-portal-deploy.sh: ok" || { echo "test-wcmc-data-portal-deploy.sh: FAILED"; exit 1; }
