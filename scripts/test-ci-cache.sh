#!/usr/bin/env bash
#
# test-ci-cache.sh -- static checks on roles/ci_cache (the CI download cache).
#
# Renders the role's real templates with its real defaults (ansible, no mocks)
# and checks what a converge would put on the head:
#   * every image is pinned to a release tag (no latest/nightly/untagged);
#   * every published port binds ci_cache_bind_address (head_ip), never
#     0.0.0.0 or a bare port, and ci_cache_bind_address itself is not 0.0.0.0;
#   * every service has a compose healthcheck, and the role probes every one;
#   * the vault secrets are mapped from vault_ci_cache_* and asserted (empty,
#     "dummy", "CHANGE-ME", "CHANGE_ME" refused), and listed in vault.yml.example;
#   * the cluster firewalld zone opens exactly the role's ports;
#   * the nginx/certbot side of maven.metabolomics.us agrees with the role;
#   * every config template cites its tool's docs; the prune list never names
#     the hosted Maven repos; site.yml wires the role to `hosts: head`.
# The rendered nginx configs also get a real `nginx -t` when nginx is installed.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
A="$ROOT/ansible"
R="$A/roles/ci_cache"
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

command -v ansible >/dev/null 2>&1 || { echo "FAIL: ansible not installed"; exit 1; }
# Ansible's own interpreter has jinja2 and PyYAML; the system python3 may not.
PY="$(head -1 "$(command -v ansible)" | sed -n 's/^#! *//p' | awk '{print $1}')"
[ -n "$PY" ] && "$PY" -c 'import yaml' 2>/dev/null || PY=python3
"$PY" -c 'import yaml' 2>/dev/null || { echo "FAIL: no python with PyYAML found"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
: > "$tmp/ansible.cfg"
render(){ # $1 template path, $2 out, $3 extra-vars json
  local err="$tmp/render.err"
  if ( cd "$tmp" && ANSIBLE_CONFIG="$tmp/ansible.cfg" ansible -i localhost, localhost -c local \
      -e ansible_become=false -m ansible.builtin.template -a "src=$1 dest=$2" \
      -e "@$R/defaults/main.yml" -e '{"head_ip":"192.168.5.31"}' -e "${3:-{\}}" ) >"$err" 2>&1; then
    return 0; fi
  sed 's/^/    render: /' "$err" >&2; return 1
}

render "$R/templates/docker-compose.yml.j2" "$tmp/docker-compose.yml" \
  && ok "compose file renders" || bad "compose file does not render"
for t in verdaccio.yaml downloads.conf ci-cache-prune ci-cache-prune.service ci-cache-prune.timer; do
  render "$R/templates/$t.j2" "$tmp/$t" && ok "$t renders" || bad "$t does not render"
done
render "$R/templates/registry.yml.j2" "$tmp/registry.yml" \
  '{"ci_cache_registry_service":"registry-ghcr","ci_cache_registry_upstream":"https://ghcr.io"}' \
  && ok "registry.yml renders" || bad "registry.yml does not render"
render "$R/templates/reposilite-shared.json.j2" "$tmp/configuration.shared.json" \
  && ok "configuration.shared.json renders" || bad "configuration.shared.json does not render"
( cd "$tmp" && ANSIBLE_CONFIG="$tmp/ansible.cfg" ansible -i localhost, localhost -c local \
    -e ansible_become=false -m ansible.builtin.template \
    -a "src=$A/roles/nginx/templates/ci-cache-maven.conf.j2 dest=$tmp/ci-cache-maven.conf" \
    -e "@$A/roles/nginx/defaults/main.yml" -e '{"head_ip":"192.168.5.31"}' ) >/dev/null 2>&1 \
  && ok "nginx vhost ci-cache-maven.conf renders" || bad "nginx vhost ci-cache-maven.conf does not render"

# Everything structural, in one python pass over the rendered files and the repo's YAML.
"$PY" - "$ROOT" "$tmp" <<'PY' || fail=1
import json, re, sys, yaml
root, tmp = sys.argv[1], sys.argv[2]
A = f"{root}/ansible"; R = f"{A}/roles/ci_cache"
yaml.SafeLoader.add_constructor("!vault", lambda l, n: "<vaulted>")
load = lambda p: yaml.safe_load(open(p))
bad = 0
def check(c, msg):
    global bad
    print(("  ok: " if c else "  FAIL: ") + msg); bad |= (not c)

d = load(f"{R}/defaults/main.yml")
compose = load(f"{tmp}/docker-compose.yml")
services = compose.get("services", {})
expected = {"registry-dockerhub", "registry-ghcr", "verdaccio", "proxpi", "athens", "reposilite", "downloads"}
check(set(services) == expected, f"compose has exactly the 7 cache services ({sorted(services)})")

pin = re.compile(r"^[a-z0-9./-]+:v?[0-9]+\.[0-9]+(\.[0-9]+)?$")
for k, img in d["ci_cache_images"].items():
    check(bool(pin.match(img)) and not re.search(r":(latest|nightly|stable|main)$", img),
          f"image {k} pinned to a release tag ({img})")
bind = "192.168.5.31"
check(str(d["ci_cache_bind_address"]).startswith("{{ head_ip"), "ci_cache_bind_address defaults to head_ip")
check("0.0.0.0" not in str(d["ci_cache_bind_address"]), "ci_cache_bind_address is not 0.0.0.0")
for name, s in services.items():
    img = s.get("image", "")
    check(img in d["ci_cache_images"].values(), f"{name}: image comes from ci_cache_images ({img})")
    ports = s.get("ports", [])
    check(len(ports) == 1, f"{name}: publishes exactly one port")
    for p in ports:
        parts = str(p).split(":")
        check(len(parts) == 3 and parts[0] == bind, f"{name}: port {p} binds {bind} only")
        check("0.0.0.0" not in str(p), f"{name}: port {p} is not 0.0.0.0")
    hc = s.get("healthcheck", {})
    check(isinstance(hc.get("test"), list) and hc["test"][0] == "CMD" and not hc.get("disable"),
          f"{name}: has a compose healthcheck ({' '.join(hc.get('test', [])[1:3])})")
    check(s.get("restart") == "unless-stopped", f"{name}: restart unless-stopped")
    for v in s.get("volumes", []):
        src = str(v).split(":")[0]
        check(src.startswith(d["ci_cache_data_root"].split("{")[0]) or src.startswith("/opt/ci-cache/"),
              f"{name}: volume {src} is under the data root or the project dir")
published = sorted(int(str(p).split(":")[1]) for s in services.values() for p in s.get("ports", []))
check(published == sorted(d["ci_cache_ports"].values()), f"published ports == ci_cache_ports ({published})")

# The role's final probe covers every service.
tasks = open(f"{R}/tasks/main.yml").read()
probe = tasks[tasks.index("Probe each cache's health URL"):]
for name in expected:
    check(f"name: {name}," in probe, f"final probe covers {name}")

# Secrets: mapped from the vault, asserted, documented.
hv = load(f"{A}/group_vars/head.yml")
ex = load(f"{A}/group_vars/all/vault.yml.example")
for k in ("ci_cache_reposilite_admin_token", "ci_cache_reposilite_deploy_token"):
    check(f"vault_{k}" in str(hv.get(k, "")), f"group_vars/head.yml maps {k} from vault_{k}")
    check(ex.get(f"vault_{k}") == "CHANGE-ME", f"vault.yml.example lists vault_{k}: CHANGE-ME")
    check(f"key: {k}," in tasks, f"assert task covers {k}")
assert_block = tasks[:tasks.index("Refuse to bind")]
for word in ("'dummy'", "'change-me'", "'change_me'", "length >= 16", "no_log: true"):
    check(word in assert_block, f"secret assert refuses/hides: {word}")
check(tasks.index("Refuse to run with missing or placeholder") < tasks.index("Compose project"),
      "secrets are asserted before anything is written")
for f in ("docker-compose.yml.j2", "registry.yml.j2", "verdaccio.yaml.j2", "downloads.conf.j2"):
    t = open(f"{R}/templates/{f}").read()
    check(not re.search(r"ci_cache_reposilite_\w+_token|vault_", t), f"{f}: carries no secret")

# Firewall: the cluster zone opens the role's ports (fabric NIC only).
gv = load(f"{A}/group_vars/all/main.yml")
zone = {(str(p["port"]), p["proto"]) for p in gv["head_cluster_zone_ports"]}
for k, port in d["ci_cache_ports"].items():
    check((str(port), "tcp") in zone, f"firewalld cluster zone opens {port}/tcp ({k})")

# nginx/certbot side of the public Maven name.
nd = load(f"{A}/roles/nginx/defaults/main.yml")
cd = load(f"{A}/roles/certbot/defaults/main.yml")
name = d["ci_cache_maven_public_name"]
check(nd["ci_cache_maven_public_name"] == name, f"nginx and ci_cache agree on the public name ({name})")
check(nd["ci_cache_maven_port"] == d["ci_cache_ports"]["maven"], "nginx ci_cache_maven_port == ci_cache_ports.maven")
check(nd["ci_cache_bind_address"] == d["ci_cache_bind_address"], "nginx and ci_cache agree on the bind address")
check(name in nd["nginx_prereq_certs"], "nginx refuses the vhost until its certificate exists (nginx_prereq_certs)")
check("ci-cache-maven.conf" in nd["nginx_templated_vhosts"], "vhost listed in nginx_templated_vhosts (purge keeps it)")
check(any(c["name"] == name and c["domains"] == [name] for c in cd["certbot_webroot_certs"]),
      "certbot issues the certificate (certbot_webroot_certs, HTTP-01)")
check(name in cd["certbot_webroot_lineages"], "certbot keeps the lineage on webroot renewal")
vh = open(f"{tmp}/ci-cache-maven.conf").read()
check(f"server {bind}:{d['ci_cache_ports']['maven']};" in vh, "vhost proxies to Reposilite on the bind address")
check(re.search(r"location \^~ /maven-central/ \{\s*return 403;", vh) is not None,
      "public vhost does not serve the maven-central proxy")
check(re.search(r"location \^~ /public/ \{\s*return 403;", vh) is not None,
      "public vhost does not serve the public aggregate (it reaches Maven Central)")
check(f"/etc/letsencrypt/live/{name}/fullchain.pem" in vh, "vhost uses the certbot lineage")

# Reposilite repos: hosted releases/snapshots + the maven-central proxy.
sc = json.load(open(f"{tmp}/configuration.shared.json"))
repos = {r["id"]: r for r in sc["maven"]["repositories"]}
check(set(repos) == {"releases", "snapshots", "thirdparty", "legacy", "maven-central", "public"}, f"Reposilite repos ({sorted(repos)})")
check(all(repos[r]["proxied"] == [] for r in ("releases", "snapshots", "thirdparty", "legacy")), "lab repos are hosted (no mirrors)")
pub = repos["public"]["proxied"]
check([m["reference"] for m in pub][:5] == ["releases", "snapshots", "thirdparty", "legacy", "maven-central"],
      "public resolves hosted repos first, then legacy, then maven-central")
check(all(m["store"] is False for m in pub[:5]) and all(m["allowedExtensions"] == [] for m in pub),
      "local members are not re-stored; every file type passes")
check(all(m["reference"].startswith("https://") and m["store"] is True for m in pub[5:]),
      "remote members are https and store what they return")
check(repos["public"]["resolutionCacheMaxEntries"] > 0, "public has a resolution cache (needed for an aggregate)")
check(not repos["releases"]["redeployment"] and not repos["legacy"]["redeployment"], "releases and legacy refuse redeployment")
mc = repos["maven-central"]["proxied"]
check(len(mc) == 1 and mc[0]["store"] is True and mc[0]["reference"].startswith("https://repo.maven.apache.org/"),
      "maven-central proxies Maven Central and stores what it fetches")
check(sc["web"]["forwardedIp"] == "", "web.forwardedIp empty (reached directly and via nginx)")

# Size limits exist for every service (A11).
regc = load(f"{tmp}/registry.yml")
check(regc["proxy"]["ttl"] and regc["storage"]["delete"]["enabled"] is True, "registry: proxy.ttl with delete enabled")
check(regc["proxy"]["remoteurl"] == "https://ghcr.io", "registry: one upstream per instance")
env = services["proxpi"]["environment"]
check(int(env["PROXPI_CACHE_SIZE"]) > 0 and env["PROXPI_CACHE_DIR"], "proxpi: PROXPI_CACHE_SIZE set")
dl = open(f"{tmp}/downloads.conf").read()
check(re.search(r"max_size=\S+", dl) and re.search(r"inactive=\S+", dl), "downloads: proxy_cache_path max_size + inactive")
check("proxy_cache_valid 200 " in dl and not re.search(r"proxy_cache_valid\s+(any|30[0-9])", dl),
      "downloads: only 200 is cacheable (a 3xx is never cached)")
check("error_page 301 302 303 307 308 = @ci_dl_follow;" in dl and "proxy_intercept_errors on;" in dl,
      "downloads: redirects are followed")
for u in d["ci_cache_download_upstreams"]:
    check(f"location ~ ^/{u['prefix']}/" in dl, f"downloads: /{u['prefix']}/ -> {u['url']}")
prune_names = {t["name"] for t in d["ci_cache_prune_targets"]}
check({"registry-dockerhub", "registry-ghcr", "verdaccio", "athens", "maven-central"} <= prune_names,
      f"ci-cache-prune caps the caches without a size limit ({sorted(prune_names)})")
check(not any(re.search(r"/repositories/(releases|snapshots)\b", t["path"]) for t in d["ci_cache_prune_targets"]),
      "ci-cache-prune never touches the hosted Maven repos")

# Every config template cites its tool's documentation.
for f in ("registry.yml.j2", "verdaccio.yaml.j2", "reposilite-shared.json.j2", "downloads.conf.j2",
          "docker-compose.yml.j2"):
    t = open(f"{R}/templates/{f}").read()
    check(re.search(r"https://\S+", t) is not None, f"{f} cites its docs")

# site.yml: hosts head, tag ci_cache.
site = load(f"{A}/site.yml")
plays = [p for p in site if p.get("hosts") == "head" and
         any(isinstance(r, dict) and r.get("role") == "ci_cache" for r in p.get("roles", []))]
check(len(plays) == 1, "site.yml runs ci_cache in a `hosts: head` play")
if plays:
    r = [r for r in plays[0]["roles"] if isinstance(r, dict) and r.get("role") == "ci_cache"][0]
    check("ci_cache" in r.get("tags", []), "ci_cache role carries tag ci_cache")
    order = [x.get("role") for x in plays[0]["roles"] if isinstance(x, dict)]
    check(order.index("ci_cache") > max(order.index("docker"), order.index("nginx"), order.index("certbot")),
          "ci_cache runs after docker, certbot and nginx")

# Runbook: client settings and limits are written down.
rb = open(f"{root}/docs/runbooks/ci-cache.md").read()
for w in ("registry-mirrors", "insecure-registries", "npm_config_registry", "PIP_INDEX_URL", "PIP_TRUSTED_HOST",
          "UV_DEFAULT_INDEX", "GOPROXY", "mirrorOf", "ci-cache-prune", "PROXPI_CACHE_SIZE", "max_size",
          "proxy.ttl", "quota", "vault_ci_cache_reposilite_admin_token", "vault_ci_cache_reposilite_deploy_token"):
    check(w in rb, f"runbook mentions {w}")
sys.exit(1 if bad else 0)
PY

# The prune script is valid bash.
bash -n "$tmp/ci-cache-prune" && ok "ci-cache-prune parses (bash -n)" || bad "ci-cache-prune does not parse"

# A real nginx -t on both rendered nginx configs, when nginx is installed.
if command -v nginx >/dev/null 2>&1; then
  T="$tmp/nginx"; mkdir -p "$T/le" "$T/cache" "$T/logs"
  if openssl req -x509 -nodes -newkey rsa:2048 -days 1 -keyout "$T/le/privkey.pem" \
       -out "$T/le/fullchain.pem" -subj /CN=test >/dev/null 2>&1; then
    ca=/etc/ssl/certs/ca-certificates.crt; [ -f "$ca" ] || ca=/etc/ssl/cert.pem
    sed -e "s#/var/cache/ci-downloads#$T/cache#; s#/etc/ssl/certs/ca-certificates.crt#$ca#; s#/var/log/nginx/access.log#$T/logs/a.log#" \
      "$tmp/downloads.conf" > "$T/downloads.conf"
    sed -e "s#/etc/letsencrypt/live/[^/]*/#$T/le/#; s#/var/log/nginx#$T/logs#; s#include conf.d/tls-common.inc#include $A/roles/nginx/files/conf.d/tls-common.inc#" \
      "$tmp/ci-cache-maven.conf" > "$T/maven.conf"
    printf 'error_log %s/logs/e.log;\npid %s/nginx.pid;\nevents {}\nhttp {\n include %s/downloads.conf;\n include %s/maven.conf;\n}\n' \
      "$T" "$T" "$T" "$T" > "$T/nginx.conf"
    if out="$(nginx -t -p "$T/" -c "$T/nginx.conf" 2>&1)"; then ok "nginx -t: downloads.conf + ci-cache-maven.conf"
    else bad "nginx -t failed"; sed 's/^/    /' <<<"$out"; fi
  else
    echo "  skip: nginx -t (openssl could not make a test certificate)"
  fi
else
  echo "  skip: nginx -t (nginx not installed)"
fi

# CI's Maven settings (roles/woodpecker): rendered with test-only secrets, valid
# XML, mirror everything to the public aggregate, blocker overridden.
W="$A/roles/woodpecker"
tv="$(openssl rand -hex 12)"   # throwaway render values, generated so no credential-like literal is committed
if render "$W/templates/m2-settings.xml.j2" "$tmp/m2-settings.xml" \
     "{\"woodpecker_maven_mirror_url\":\"http://192.168.5.31:18595/public\",\"woodpecker_gose_nexus_snapshots_username\":\"u$tv\",\"woodpecker_gose_nexus_snapshots_password\":\"p$tv\",\"woodpecker_maven_deploy_token\":\"t$tv\"}"; then
  ok "m2-settings.xml renders"
  python3 - "$tmp/m2-settings.xml" <<'PY' && ok "m2-settings: mirror * -> /public, http blocker overridden, 3 servers" || bad "m2-settings content"
import sys, xml.etree.ElementTree as ET
ns = {"m": "http://maven.apache.org/SETTINGS/1.2.0"}
r = ET.parse(sys.argv[1]).getroot()
mirrors = {m.find("m:id", ns).text: m for m in r.findall("m:mirrors/m:mirror", ns)}
assert mirrors["ci-cache-public"].find("m:mirrorOf", ns).text == "*"
assert mirrors["ci-cache-public"].find("m:url", ns).text.endswith(":18595/public")
assert mirrors["maven-default-http-blocker"].find("m:mirrorOf", ns).text == "external:dummy:*"
assert [s.find("m:id", ns).text for s in r.findall("m:servers/m:server", ns)] == ["releases", "snapshots", "fiehnlab-maven"]
assert r.find("m:localRepository", ns) is None
PY
else
  bad "m2-settings.xml does not render"
fi

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
