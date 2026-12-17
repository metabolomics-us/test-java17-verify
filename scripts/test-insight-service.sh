#!/usr/bin/env bash
# test-insight-service.sh -- offline checks on the insight.metabolomics.us rollout:
# the vhost renders (open by default, gated when asked), the port agrees across
# roles, the certificate is declared and gated, and the role holds no secret.
# Renders the real template with the real nginx defaults (ansible, no mocks). When
# NGINX_T_DOCKER=1 and docker can run an nginx:1.20 image locally, also runs a
# real `nginx -t` on the rendered file.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
A="$ROOT/ansible"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
: > "$tmp/ansible.cfg"
# An empty ANSIBLE_CONFIG: the repo's ansible.cfg wants ~/.fiehnlab-vault-pass and
# become, neither of which exists in CI (that is what made this fail there).
render(){ # $1 out, $2 extra-vars json; the renderer's stderr is shown on failure
  local err="$tmp/render.err"
  if ( cd "$tmp" && ANSIBLE_CONFIG="$tmp/ansible.cfg" ansible -i localhost, localhost -c local \
      -e ansible_become=false -m ansible.builtin.template \
      -a "src=$A/roles/nginx/templates/insight.conf.j2 dest=$1" \
      -e "@$A/roles/nginx/defaults/main.yml" -e "$2" ) >"$err" 2>&1; then return 0; fi
  sed 's/^/    render: /' "$err" >&2; return 1
}
render "$tmp/open.conf" '{}' && ok "open vhost renders" || bad "open vhost does not render"
render "$tmp/gated.conf" '{"insight_allowed_networks":["10.0.0.0/8","128.120.0.0/16"]}' \
  && ok "gated vhost renders" || bad "gated vhost does not render"

geo_open="$(sed -n '/^geo/,/^}/p' "$tmp/open.conf")"
grep -q 'default *1;' <<<"$geo_open" && ! grep -q '/' <<<"$geo_open" \
  && ok "default is open (geo default 1)" || bad "default vhost is not open"
sed -n '/^geo/,/^}/p' "$tmp/gated.conf" | grep -q 'default *0;' && grep -q '128.120.0.0/16 *1;' "$tmp/gated.conf" \
  && ok "setting insight_allowed_networks closes the geo default" || bad "gate does not render"
[ "$(grep -c 'insight_allowed = 0' "$tmp/gated.conf")" -eq 2 ] \
  && ok "gate applied to the :80 block and the :443 location /" || bad "gate not applied to both blocks"
grep -q 'location = /healthz' "$tmp/open.conf" && ok "/healthz location present" || bad "no /healthz location"
grep -q 'client_max_body_size 9m' "$tmp/open.conf" && ok "9m body cap" || bad "body cap missing"
grep -q 'burst=60' "$tmp/open.conf" && ok "burst 60 (> ~25 per page load)" || bad "burst missing"
grep -q 'include conf.d/tls-common.inc' "$tmp/open.conf" && ok "tls-common.inc included" || bad "tls-common.inc missing"

p1=$(sed -n 's/^insight_host_port: *//p' "$A/roles/nginx/defaults/main.yml")
p2=$(sed -n 's/^insight_host_port: *//p' "$A/roles/insight_deploy/defaults/main.yml")
[ -n "$p1" ] && [ "$p1" = "$p2" ] && ok "port $p1 agrees between nginx and insight_deploy" || bad "port mismatch: '$p1' vs '$p2'"

grep -q 'name: insight.metabolomics.us' "$A/roles/certbot/defaults/main.yml" \
  && ok "certbot issues insight.metabolomics.us (DNS-01)" || bad "certbot lineage missing"
grep -q -- '- insight.metabolomics.us' "$A/roles/nginx/defaults/main.yml" \
  && ok "vhost gated on the certificate" || bad "nginx_prereq_certs missing"
grep -q -- '- insight.conf' "$A/roles/nginx/defaults/main.yml" \
  && ok "insight.conf is a managed (purge-safe) vhost" || bad "insight.conf not in nginx_templated_vhosts"

if grep -rniE 'vault_insight|gateway\.key|key_file' "$A/roles/insight_deploy" >/dev/null; then
  bad "insight_deploy still references a service key"; else ok "insight_deploy holds no secret"; fi
# config.yaml is a single-file bind mount: without --force-recreate a config
# change leaves the running container on the old file (2026-12-17).
grep -qE 'docker compose up .*--force-recreate' "$A/roles/insight_deploy/handlers/main.yml" \
  && ok "config change force-recreates the container" || bad "insight handler lacks --force-recreate"
grep -q '^default_model_family: ' "$A/roles/insight_deploy/templates/config.yaml.j2" \
  && ok "config renders default_model_family (best-quant default)" || bad "config.yaml.j2 lacks default_model_family"

if [ "${NGINX_T_DOCKER:-0}" = 1 ] && command -v docker >/dev/null; then
  c="$tmp/c"; mkdir -p "$c/conf.d" "$c/live/insight.metabolomics.us"
  openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj /CN=insight.metabolomics.us \
    -keyout "$c/live/insight.metabolomics.us/privkey.pem" -out "$c/live/insight.metabolomics.us/fullchain.pem" 2>/dev/null
  cp "$A/roles/nginx/files/conf.d/tls-common.inc" "$c/conf.d/"
  cp "$tmp/gated.conf" "$c/conf.d/insight.conf"
  printf 'events{}\nhttp{ include /etc/nginx/conf.d/insight.conf; }\n' > "$c/nginx.conf"
  docker run --rm -v "$c/nginx.conf:/etc/nginx/nginx.conf:ro" -v "$c/conf.d:/etc/nginx/conf.d:ro" \
    -v "$c/live:/etc/letsencrypt/live:ro" nginx:1.20.1 nginx -t 2>&1 | tail -3
  [ "${PIPESTATUS[0]}" -eq 0 ] && ok "real nginx -t on the gated vhost" || bad "nginx -t failed"
fi
[ $fail -eq 0 ] && echo "test-insight-service.sh: ok" || { echo "test-insight-service.sh: FAILED"; exit 1; }
