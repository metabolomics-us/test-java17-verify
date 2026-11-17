# /etc/nginx/conf.d/flasheic-site.inc
#
# Static website + public telemetry, included from the TLS server block of
# flasheic.conf. Needs these http-level names from flasheic.conf / the
# ratelimit conf: $flasheic_site_home, $flasheic_telemetry_window,
# $flasheic_asset_cache, $flasheic_vary_accept, zone flasheic_telemetry.
#
# Site root is a symlink managed by deploy/whiteale/site/release-site.sh;
# swapping it needs no nginx reload.

# GET / with an HTML Accept is the SPA; every other request for / (curl's */*,
# application/json, POST ...) falls through to `location /` and the backend.
if ($flasheic_site_home) { rewrite ^/$ /_flasheic_spa_index last; }

# `internal` + a private name: reachable only via the rewrite / try_files below,
# so an external GET /index.html still falls through to the backend as before.
location = /_flasheic_spa_index {
    internal;
    # extensionless name => nginx would send default_type, so say text/html.
    default_type text/html;
    alias /srv/flasheic-site/current/index.html;
    add_header Cache-Control "no-cache" always;
    add_header Vary $flasheic_vary_accept always;
    include conf.d/flasheic-site-headers.inc;
}

# Fingerprinted build output. Never forwarded to compute nodes: 404 if absent.
location /assets/ {
    root /srv/flasheic-site/current;
    try_files $uri =404;
    # immutable only for successful responses; a 404 must not be cached long.
    add_header Cache-Control $flasheic_asset_cache always;
    include conf.d/flasheic-site-headers.inc;
}

# SPA client-side routes (and subpaths). Unknown files fall back to index.html.
location ~ ^/(viewer|performance|about)(/|$) {
    root /srv/flasheic-site/current;
    try_files $uri /_flasheic_spa_index;
    add_header Cache-Control "no-cache" always;
    include conf.d/flasheic-site-headers.inc;
}
location ~ ^/docs/(rest|mcp|map-server)(/|$) {
    root /srv/flasheic-site/current;
    try_files $uri /_flasheic_spa_index;
    add_header Cache-Control "no-cache" always;
    include conf.d/flasheic-site-headers.inc;
}

# Public telemetry: static JSON written atomically by the collector. Never
# proxied to compute nodes or Prometheus.
#
# Validation is deliberately NOT done with `if`/`return`/`rewrite` here: those run
# in the rewrite phase, BEFORE limit_req, so garbage requests would bypass the
# limit. try_files runs after it; a missing file (or an invalid window, which maps
# to a name that cannot exist) falls to the named location that picks 400/503/405.
location = /api/public/telemetry {
    limit_req zone=flasheic_telemetry burst=20 nodelay;
    limit_req_status 429;
    default_type application/json;
    root /srv/flasheic-telemetry/public;
    try_files /telemetry-$flasheic_telemetry_window.json @flasheic_telemetry_unavailable;
    add_header Cache-Control "public, max-age=30";
    include conf.d/flasheic-site-headers.inc;
}
location @flasheic_telemetry_unavailable {
    default_type application/json;
    include conf.d/flasheic-site-headers.inc;
    if ($request_method !~ ^(GET|HEAD)$) { return 405; }
    if ($flasheic_telemetry_window = invalid) { return 400 '{"error":"invalid_window"}'; }
    return 503 '{"available":false}';
}
