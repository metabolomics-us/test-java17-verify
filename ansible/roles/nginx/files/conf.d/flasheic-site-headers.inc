# /etc/nginx/conf.d/flasheic-site-headers.inc
#
# Response headers for static-site locations only. nginx add_header is NOT
# additive across levels: any add_header in a location replaces the ones from
# the server block. So these are included in every static location instead of
# being set at server level -- server level must stay header-free so proxied
# API responses are unchanged (and never gain Access-Control-*).
add_header Content-Security-Policy "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'" always;
add_header Referrer-Policy "no-referrer" always;
add_header X-Content-Type-Options "nosniff" always;
add_header Permissions-Policy "camera=(), microphone=(), geolocation=()" always;
