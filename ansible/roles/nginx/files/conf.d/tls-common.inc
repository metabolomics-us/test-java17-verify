# /etc/nginx/conf.d/tls-common.inc
#
# Shared TLS settings for every API fronted by this host. `.inc`, not `.conf`,
# so nginx's `include conf.d/*.conf` does not try to parse it as a server block.
#
# Include it inside each API's `server { ... }` after its own ssl_certificate
# lines — the certificate is per-name, everything below is not.
#
# `listen ... http2` rather than the standalone `http2 on;` directive: that
# arrived in nginx 1.25.1 and Rocky 9 ships 1.20.1, where it is a hard
# "unknown directive" config failure. Each server block carries its own listen
# lines, so that stays with them rather than living here.

ssl_protocols       TLSv1.2 TLSv1.3;
ssl_prefer_server_ciphers off;
ssl_session_cache   shared:SSL:10m;
ssl_session_timeout 1d;
ssl_stapling        on;
ssl_stapling_verify on;

# HSTS is deliberately NOT set here. It would be inherited by every API added
# later, and committing an unfamiliar future service to HSTS is not this file's
# decision to make. Add it per server block once that service is ready for it.
