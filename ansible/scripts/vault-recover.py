#!/usr/bin/env python3
"""Rebuild group_vars/all/vault.yml by reading the secrets back off a live host.

    # on the head (needs root to read the files the secrets live in).
    # The subshell umask matters: without it the file holding every
    # secret is created world-readable and only chmod-ed afterwards.
    (umask 077; sudo python3 vault-recover.py > /tmp/vault-plain.yml)

    # then, on the control host:
    ansible-vault encrypt --vault-password-file ~/.fiehnlab-vault-pass \
        --output ansible/group_vars/all/vault.yml /tmp/vault-plain.yml
    shred -u /tmp/vault-plain.yml

WHY THIS EXISTS. On 2026-09-22 the vault password was found to be lost --
it left with the employee who created it -- and since vault.yml is loaded
by every play, NOTHING in this repository could be converged. It was
recoverable only because every secret also sits in plaintext on the
running cluster. This script is that recovery, written down, so the
password stops being a single point of failure: lose it again and this is
a twenty-minute chore rather than a crisis.

The corollary matters more than the script: A SECRET THAT EXISTS ONLY IN
THE VAULT CANNOT BE RECOVERED THIS WAY. If you ever add one, either give
it an entry below that can read it back from wherever it is deployed, or
accept that it must be regenerated and re-applied by hand.

Values are printed to stdout as YAML (JSON-quoted, so quoting is safe).
Redirect it to a file; never paste it into a terminal you do not own. The
progress report on stderr shows only lengths and hash prefixes.
"""
import base64
import glob
import hashlib
import json
import re
import sys
import urllib.parse

# (variable, path, how to pull the value out of that file's bytes)
#
# Keep in step with group_vars/all/vault.yml.example. The woodpecker_*
# names are NOT vault_-prefixed -- the role reads them directly, which is
# how they were nearly missed during the 2026-09 rebuild.
def _line(key):
    return lambda b: (lambda m: m.group(1).decode("utf-8", "replace").strip() if m else None)(
        re.search(rb"(?m)^%s\s*=\s*(.*)$" % re.escape(key.encode()), b))

def _quoted(pattern):
    return lambda b: (lambda m: m.group(1).decode("utf-8", "replace") if m else None)(re.search(pattern, b))

def _tokens(key):
    """WPCI_GIT_TOKENS="<owner>=<token> ..." -> {owner: token}."""
    def get(b):
        raw = _line(key)(b)
        if not raw:
            return None
        pairs = [p.split("=", 1) for p in raw.strip("'\"").split() if "=" in p]
        return {o: t for o, t in pairs} or None
    return get

def _json_path(*keys):
    """Walk a JSON config. Returns None rather than raising on a file that
    is unparseable or shaped differently, so one bad config is reported as
    one MISSING line instead of aborting the whole recovery."""
    def get(b):
        try:
            node = json.loads(b)
        except ValueError:
            return None
        for k in keys:
            if not isinstance(node, dict) or k not in node:
                return None
            node = node[k]
        return node if isinstance(node, str) else None
    return get


def _b64(b):
    return base64.b64encode(b).decode()

def _whole(b):
    return b.decode("utf-8", "replace").strip()

SOURCES = [
    ("vault_slurmdbd_db_password",        "/etc/slurm/slurmdbd.conf",        _line("StoragePass")),
    ("vault_beegfs_conn_auth",            "/etc/beegfs/connauthfile",        _whole),
    ("vault_grafana_admin_password",      "/etc/grafana/grafana.ini",        _quoted(rb"(?m)^\s*admin_password\s*=\s*(.*)$")),
    ("vault_prometheus_scrape_password",  "/etc/prometheus/prometheus.yml",  _quoted(rb"password:\s*'([^']+)'")),
    # The DSN is rendered through Jinja's `urlencode`, so what is stored is
    # percent-escaped. Decoding is not cosmetic: today's alphanumeric
    # password survives a round trip, but one containing @ : % + & = , ;
    # or a space would be re-encoded on the next converge and the exporter
    # would fail to authenticate.
    ("vault_postgres_storage_password",   "/etc/prometheus/postgres-storage-exporter-*.env",
                                          lambda b: (lambda m: urllib.parse.unquote(m.group(1).decode()) if m else None)(
                                              re.search(rb"DATA_SOURCE_NAME=postgresql://[^:]+:([^@]+)@", b))),
    ("vault_github_deploy_key_b64",       "/root/.ssh/github_deploy",        _b64),
    ("vault_cluster_ssh_private_key_b64", "/root/.ssh/cluster",              _b64),
    ("vault_hive_remote_write_token",     "/etc/nginx/private/hive-remote-write-auth.inc",
                                          _quoted(rb"[Bb]earer\s+([A-Za-z0-9._~+/=-]{16,})")),
    ("woodpecker_agent_secret",           "/etc/woodpecker/server.env",      _line("WOODPECKER_AGENT_SECRET")),
    ("woodpecker_grpc_secret",            "/etc/woodpecker/server.env",      _line("WOODPECKER_GRPC_SECRET")),
    ("woodpecker_github_client",          "/etc/woodpecker/server.env",      _line("WOODPECKER_GITHUB_CLIENT")),
    ("woodpecker_github_secret",          "/etc/woodpecker/server.env",      _line("WOODPECKER_GITHUB_SECRET")),
    ("woodpecker_api_token",              "/etc/woodpecker/dispatch.env",    _line("WOODPECKER_TOKEN")),
    # Clone credentials. BOTH are listed and BOTH are optional, because
    # exactly which one is in use changes as the per-owner tokens are
    # minted -- and the role accepts either. Recovering only the modern
    # one would have been silent data loss while WPCI_GIT_TOKENS was
    # still empty and the deprecated GITHUB_TOKEN was the single
    # credential every clone depended on (true on 2026-09-23).
    ("woodpecker_forge_tokens",           "/home/wohlgemuth/.woodpecker-ci/agent.env", _tokens("WPCI_GIT_TOKENS")),
    ("woodpecker_forge_token",            "/home/wohlgemuth/.woodpecker-ci/agent.env", _line("GITHUB_TOKEN")),
    ("woodpecker_oidc_client_id",         "/etc/oauth2-proxy/ci.env",        _line("OAUTH2_PROXY_CLIENT_ID")),
    ("woodpecker_oidc_client_secret",     "/etc/oauth2-proxy/ci.env",        _line("OAUTH2_PROXY_CLIENT_SECRET")),
    ("woodpecker_oauth2_cookie_secret",   "/etc/oauth2-proxy/ci.env",        _line("OAUTH2_PROXY_COOKIE_SECRET")),
    # Only when woodpecker_forward_auth is true; absent while it is false:
    # ("woodpecker_forward_auth_forge_token", "/etc/woodpecker/server.env",
    #  _line("WOODPECKER_FORWARD_AUTH_FORGE_TOKEN")),
    # Added 2026-09-23 with the five hand-managed head services. Same file
    # layout as the CI proxy above, one hostname along.
    ("vault_grafana_oidc_client_secret",  "/etc/oauth2-proxy/grafana.env",   _line("OAUTH2_PROXY_CLIENT_SECRET")),
    ("vault_grafana_oauth2_cookie_secret", "/etc/oauth2-proxy/grafana.env",  _line("OAUTH2_PROXY_COOKIE_SECRET")),
    # ov.conf is JSON, not KEY=VALUE, so it needs its own extractor. The same
    # key is ALSO deployed as /etc/viking-portal/upstream-root-key (the
    # caller's copy, verified identical on 2026-09-23); ov.conf is read here
    # because it is the definition rather than a copy of it.
    ("vault_viking_upstream_root_api_key", "/etc/viking-upstream/ov.conf",   _json_path("server", "root_api_key")),
    # Added 2026-10-08: the viking-portal secret files are now vault-managed
    # (roles/viking writes them). Each is a whole-file secret, read straight back.
    ("vault_viking_cognito_client_secret", "/etc/viking-portal/cognito-secret", _whole),
    ("vault_viking_database_url",          "/etc/viking-portal/database-url",   _whole),
    ("vault_viking_legacy_token",          "/etc/viking-portal/legacy-token",   _whole),
    # Added 2026-09-24 with the certbot role: the Route53 key the unprivileged
    # certbot container uses for the dns-route53 lineages. An AWS INI file,
    # so `key = value` lines, same as the env files above.
    ("vault_certbot_aws_access_key_id",     "/var/lib/certbot/.aws/credentials", _line("aws_access_key_id")),
    ("vault_certbot_aws_secret_access_key", "/var/lib/certbot/.aws/credentials", _line("aws_secret_access_key")),
]


def read(path):
    """First READABLE match, not merely the first match: one unreadable
    exporter env must not hide a readable sibling."""
    why = path
    for p in sorted(glob.glob(path)) or [path]:
        try:
            with open(p, "rb") as f:
                return f.read(), p
        except OSError as e:
            why = "%s (%s)" % (p, e.__class__.__name__)
    return None, why


# Optional individually, but the role asserts that at least one of them is
# set, so the script does too.
CLONE_CREDENTIALS = ("woodpecker_forge_tokens", "woodpecker_forge_token")


def main():
    out, missing = {}, []
    for var, path, extract in SOURCES:
        blob, where = read(path)
        value = extract(blob) if blob else None
        if not value:
            if var in CLONE_CREDENTIALS:
                print("%-38s absent    %s" % (var, where), file=sys.stderr)
            else:
                missing.append(var)
                print("%-38s MISSING   %s" % (var, where), file=sys.stderr)
            continue
        out[var] = value if isinstance(value, dict) else value.strip("'\"")
        shown = json.dumps(out[var], sort_keys=True)
        print("%-38s len=%-4d sha256=%s  %s" % (
            var, len(shown), hashlib.sha256(shown.encode()).hexdigest()[:12], where),
            file=sys.stderr)

    print("---")
    print("# Recovered from the live host by ansible/scripts/vault-recover.py.")
    for var, value in out.items():
        print("%s: %s" % (var, json.dumps(value)))

    if not any(c in out for c in CLONE_CREDENTIALS):
        missing.append(" or ".join(CLONE_CREDENTIALS))

    if missing:
        # Loud, and a non-zero exit: an incomplete vault converges into
        # empty secrets, and several roles assert against exactly that.
        print("\n%d value(s) NOT recovered: %s" % (len(missing), ", ".join(missing)),
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
