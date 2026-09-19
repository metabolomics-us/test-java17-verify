# /etc/nginx/conf.d/flasheic-admin.inc
#
# Shared body for the token-gated endpoints. Included from three `location`
# blocks in flasheic.conf so the proxy settings cannot drift between them.
#
# The application already requires METRICS_TOKEN / DIAGNOSTICS_TOKEN via
# X-Admin-Token. This adds the network gate those endpoints used to get for free
# from sitting behind an ALB in a private VPC.

if ($flasheic_admin_ok = 0) { return 403; }

proxy_pass http://flasheic_backend;
proxy_http_version 1.1;
proxy_set_header Connection "";
proxy_set_header Host              $host;
proxy_set_header X-Real-IP         $remote_addr;
proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Proto $scheme;

proxy_connect_timeout 5s;
proxy_read_timeout    75s;
proxy_buffering off;

# /metrics aggregates one node's workers only. Do NOT fail over between nodes
# here: silently answering with the other node's numbers would corrupt the
# scrape. Prometheus should target each node directly (see README.md §Scraping).
proxy_next_upstream off;
