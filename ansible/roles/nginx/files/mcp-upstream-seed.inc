# Seed for /etc/nginx/mcp/upstream.inc: the pre-Slurm systemd unit. Written by the
# nginx role only when the file does not exist; the mcp role replaces it at rollout.
upstream mcp_backend {
    server 127.0.0.1:8180;
    keepalive 16;
}
