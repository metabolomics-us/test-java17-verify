#!/usr/bin/env bash
# Copy the Woodpecker CI secrets from the RUNNING server into the encrypted
# vault, so nobody retypes them and a rebuild can recreate CI.
#
#   scripts/ci-import-secrets.sh [ssh-host]      # default: fry
#
# Sources (read over ssh; values are never printed, only key names + lengths):
#   /etc/woodpecker/server.env   GitHub OAuth app, agent + gRPC secrets, DB DSN
#   /etc/oauth2-proxy/ci.env     Cognito client id/secret + cookie secret
#                                (NOT the docker container oauth2-proxy: that is the
#                                 status/grafana proxy with a different client)
# Writes to group_vars/all/vault.yml (ansible-vault, password file from
# ansible.cfg). Idempotent: re-running replaces the same keys.
set -euo pipefail
SRC="${1:-fry}"
cd "$(dirname "$0")/.."
VAULT=group_vars/all/vault.yml
umask 077
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

ssh "$SRC" 'sudo cat /etc/woodpecker/server.env' > "$tmp/server.env"
ssh "$SRC" 'sudo cat /etc/oauth2-proxy/ci.env' > "$tmp/proxy.env"
ansible-vault view "$VAULT" > "$tmp/vault.yml"

python3 - "$tmp" <<'PY'
import json, re, sys
d = sys.argv[1]
def env(path):
    out = {}
    for line in open(path):
        m = re.match(r'([A-Z0-9_]+)=(.*)$', line.rstrip('\n'))
        if m: out[m.group(1)] = m.group(2)
    return out
s, p = env(f'{d}/server.env'), env(f'{d}/proxy.env')
want = {
 'vault_woodpecker_github_client':      s.get('WOODPECKER_GITHUB_CLIENT'),
 'vault_woodpecker_github_secret':      s.get('WOODPECKER_GITHUB_SECRET'),
 'vault_woodpecker_agent_secret':       s.get('WOODPECKER_AGENT_SECRET'),
 'vault_woodpecker_grpc_secret':        s.get('WOODPECKER_GRPC_SECRET'),
 'vault_woodpecker_database_dsn':       s.get('WOODPECKER_DATABASE_DATASOURCE'),
 'vault_woodpecker_oidc_client_id':     p.get('OAUTH2_PROXY_CLIENT_ID'),
 'vault_woodpecker_oidc_client_secret': p.get('OAUTH2_PROXY_CLIENT_SECRET'),
 'vault_woodpecker_oauth2_cookie_secret': p.get('OAUTH2_PROXY_COOKIE_SECRET'),
}
missing = [k for k, v in want.items() if not v]
if missing: sys.exit('missing from the source: ' + ', '.join(missing))
lines = [l for l in open(f'{d}/vault.yml').read().splitlines()
         if not any(l.startswith(k + ':') for k in want)]
lines += [f'{k}: {json.dumps(v)}' for k, v in want.items()]
open(f'{d}/vault.new', 'w').write('\n'.join(lines) + '\n')
for k, v in want.items(): print(f'  {k}  ({len(v)} chars)')
PY
ansible-vault encrypt "$tmp/vault.new" --output "$VAULT" >/dev/null
echo "vault updated: $VAULT"
