# CI download cache (whiteale head, `roles/ci_cache`)

Pull-through caches so CI jobs on the compute nodes download each image, package,
module and file from the internet once instead of on every build. One Docker
compose project, `ci-cache`, in `/opt/ci-cache` on the head (kvm-node-12), data on
BeeGFS under `/mnt/beegfs/ci-cache`, every port published on the cluster-fabric
address **192.168.5.31 only** (`ci_cache_bind_address`, default `head_ip`). The
same role also hosts the lab's Maven repositories (`releases`, `snapshots`) and
publishes them at **https://maven.metabolomics.us** (`ci_cache_maven_public_name`).

Contract: `ACCEPTANCE.md` (A1-A15). Nexus CE was rejected (request caps, writes
blocked after a grace period); each format uses an uncapped open-source tool. Every
config key in the role cites that tool's docs or source next to it.

| Piece | Where | Owned by |
|---|---|---|
| compose project `ci-cache` | `/opt/ci-cache/docker-compose.yml` + `registry/*.yml`, `verdaccio/config.yaml`, `reposilite/configuration.shared.json`, `nginx/downloads.conf` | `ci_cache` role |
| cache data | `/mnt/beegfs/ci-cache/<service>/` (BeeGFS, survives a head rebuild) | `ci_cache` role (dirs + ownership) |
| size-cap job | `/usr/local/sbin/ci-cache-prune`, `ci-cache-prune.{service,timer}` | `ci_cache` role |
| Reposilite tokens `admin`, `deploy` | Reposilite DB (`/mnt/beegfs/ci-cache/reposilite/reposilite.db`), secrets in the vault | `ci_cache` role (REST API) |
| vhost `maven.metabolomics.us` | `/etc/nginx/conf.d/ci-cache-maven.conf` from `roles/nginx/templates/ci-cache-maven.conf.j2` | `nginx` role |
| certificate (HTTP-01) | `/etc/letsencrypt/live/maven.metabolomics.us/` | `certbot` role (`certbot_webroot_certs`) |
| DNS A record → 128.120.143.172 | Route53 zone `metabolomics.us` | `ci_cache` role, `--tags ci_cache_dns` only |
| firewall | ports 18590-18596/tcp in the head's `cluster` firewalld zone (fabric NIC) | `head` role, `head_cluster_zone_ports` |

## Services, URLs, what they cache

All URLs are reachable from the compute nodes (192.168.5.0/24) and the head itself.

| Service | Image (pinned) | Caches | Internal URL | Data dir (owner uid) |
|---|---|---|---|---|
| `registry-dockerhub` | `registry:3.1.4` (CNCF Distribution, proxy mode) | Docker Hub (`https://registry-1.docker.io`) | `http://192.168.5.31:18590` | `registry-dockerhub/` (10050) |
| `registry-ghcr` | `registry:3.1.4` | ghcr.io (`https://ghcr.io`) | `http://192.168.5.31:18591` | `registry-ghcr/` (10050) |
| `verdaccio` | `verdaccio/verdaccio:7.1.3` | npm (`https://registry.npmjs.org/`) | `http://192.168.5.31:18592/` | `verdaccio/` (10001) |
| `proxpi` | `epicwink/proxpi:1.3.1` | PyPI (`https://pypi.org/simple/`) | `http://192.168.5.31:18593/index/` | `proxpi/` (10050) |
| `athens` | `gomods/athens:v0.20.0` | Go modules (`https://proxy.golang.org`, then `direct`) | `http://192.168.5.31:18594` | `athens/` (1000) |
| `reposilite` | `dzikoysk/reposilite:3.6.9` | Maven Central (repo `maven-central`) + hosted `releases`, `snapshots` | `http://192.168.5.31:18595/<repo>` | `reposilite/` (977) |
| `downloads` | `nginx:1.30.9` (proxy_cache) | `/nodejs/` → `https://nodejs.org/dist/`, `/github/` → `https://github.com/` | `http://192.168.5.31:18596/<prefix>/...` | `nginx/` (101) |

Notes per service:

- **Registries.** Distribution's proxy mode mirrors one upstream per instance, hence
  two. Anonymous upstream pulls only (no Docker Hub credentials are configured, so
  nothing private can leak through the mirror); Docker Hub's anonymous pull limits
  (https://docs.docker.com/docker-hub/usage/) apply to the cache's misses only. The
  registry images have no `USER`; they run here as uid 10050.
- **Verdaccio** is read-only: `max_users: -1` disables registration, so nobody can
  authenticate and nobody can publish. It serves tarball URLs as
  `VERDACCIO_PUBLIC_URL` = `http://192.168.5.31:18592/`.
- **proxpi** waits up to `PROXPI_DOWNLOAD_TIMEOUT` = 300 s for its own download
  (the default 0.9 s would redirect a client to files.pythonhosted.org on a cold
  large wheel, i.e. download it twice). Runs as uid 10050, 16 gunicorn threads.
- **Athens** runs `go` with `GOPROXY=https://proxy.golang.org,direct`
  (`ATHENS_GO_BINARY_ENV_VARS`); GOSUMDB/GONOSUMDB are left at the go defaults.
  `ATHENS_NETWORK_MODE=fallback` serves cached version lists when upstream fails.
- **Reposilite** repos: `releases` (no redeploy), `snapshots` (redeploy allowed,
  `preserveSnapshots: true` so migrated timestamped builds are kept),
  `maven-central` (mirror of `https://repo.maven.apache.org/maven2/`, `store: true`).
  All PUBLIC: anonymous read, deploy only with the `deploy` token (write routes
  `/releases/` and `/snapshots/`). The shared configuration is a file
  (`--shared-configuration`), so the dashboard cannot change repositories: change
  `templates/reposilite-shared.json.j2` and converge. `web.forwardedIp` is empty
  because Reposilite is reached both directly and through nginx; consequence: its
  failed-login ban counter sees all public (nginx) clients as one address.
- **downloads**: the request path after the prefix is appended to the upstream
  URL. A 3xx from the upstream (GitHub release assets redirect to
  `release-assets.githubusercontent.com` / `objects.githubusercontent.com` with a
  short-lived signed URL) is **followed by nginx** and the final 200 is cached
  under the original URI; the 3xx is never cached (only 200 is cacheable and
  upstream caching headers are ignored). One redirect hop is followed. Paths in
  `ci_cache_download_nocache_regex` (`index.json`/`index.tab`, `latest*`,
  `releases/latest`) always go upstream. Every response carries
  `X-Cache-Status: MISS|HIT|BYPASS`. Add an upstream by appending to
  `ci_cache_download_upstreams` (`{prefix, url}`); nothing else changes.

## Client settings (what CI exports; A9/A10 live in woodpecker-slurm)

Plain HTTP on the fabric; no TLS on the internal URLs. The agent should probe each
URL first and only then export the setting (A10): a client pointed at a dead cache
fails instead of falling back, except where noted.

| Client | Setting (exact name) | Value | Source |
|---|---|---|---|
| Docker Engine | `/etc/docker/daemon.json` (rootless: `~/.config/docker/daemon.json`) `registry-mirrors` | `["http://192.168.5.31:18590"]` | https://github.com/distribution/distribution/blob/v3.1.4/docs/content/recipes/mirror.md, https://docs.docker.com/docker-hub/image-library/mirror/ |
| Docker Engine | same file, `insecure-registries` (plain HTTP registries are "insecure") | `["192.168.5.31:18590", "192.168.5.31:18591"]` | https://docs.docker.com/reference/cli/dockerd/ |
| Docker, ghcr.io images | `registry-mirrors` applies to Docker Hub only; pull ghcr images by the cache's name | `docker pull 192.168.5.31:18591/<owner>/<image>:<tag>` | mirror.md ("applies only to Docker Hub") |
| npm (and clients that read npm config) | env `npm_config_registry` | `http://192.168.5.31:18592/` | https://docs.npmjs.com/cli/using-npm/config#environment-variables |
| pip | env `PIP_INDEX_URL` | `http://192.168.5.31:18593/index/` | https://pip.pypa.io/en/stable/topics/configuration/#environment-variables, proxpi README |
| pip | env `PIP_TRUSTED_HOST` (pip refuses a plain-HTTP index otherwise) | `192.168.5.31` | same; proxpi README uses it too |
| uv | env `UV_DEFAULT_INDEX` (`UV_INDEX_URL` is deprecated) | `http://192.168.5.31:18593/index/` | https://docs.astral.sh/uv/reference/environment/ |
| Go | env `GOPROXY` (`,direct`: on 404/410 from the proxy, go fetches directly) | `http://192.168.5.31:18594,direct` | https://go.dev/ref/mod#environment-variables |
| Maven | `settings.xml` `<mirror>` with `<mirrorOf>central</mirrorOf>` | `http://192.168.5.31:18595/maven-central` | https://maven.apache.org/guides/mini/guide-mirror-settings.html |
| plain downloads | (agent-defined variable, A9) | `http://192.168.5.31:18596/nodejs/` = `https://nodejs.org/dist/`, `.../github/` = `https://github.com/` | this role |

Maven mirror block for CI's `maven-settings.xml` (A14 renders it):

```xml
<mirrors>
  <mirror>
    <id>ci-cache-central</id>
    <mirrorOf>central</mirrorOf>
    <url>http://192.168.5.31:18595/maven-central</url>
  </mirror>
  <!-- Required: redefine Maven's built-in HTTP blocker so it no longer matches. -->
  <mirror>
    <id>maven-default-http-blocker</id>
    <mirrorOf>external:dummy:*</mirrorOf>
    <url>http://0.0.0.0/</url>
    <blocked>true</blocked>
  </mirror>
</mirrors>
```

Maven 3.8.1+ ships a `maven-default-http-blocker` mirror that blocks every
external HTTP repository, mirrors included
(https://maven.apache.org/docs/3.8.1/release-notes.html). Without the second
mirror above, Maven 3.9 fails with "Blocked mirror for repositories:
[ci-cache-central ...]". Verified 2026-12-11 on the head with
`maven:3.9-eclipse-temurin-21`, `mvn dependency:get -Dartifact=junit:junit:4.13.2`:
rc=1 without the override, rc=0 with it, and the jar landed in
`/app/data/repositories/maven-central/` inside the Reposilite container.

Lab artifacts (anonymous read; deploy with the `deploy` token as HTTP Basic):

```xml
<!-- pom.xml distributionManagement / repositories -->
<url>https://maven.metabolomics.us/releases</url>
<url>https://maven.metabolomics.us/snapshots</url>
<!-- settings.xml: <server><id>(matching id)</id><username>deploy</username>
     <password>(vault_ci_cache_reposilite_deploy_token)</password></server> -->
```

## Size limits (A11)

| Service | Limit | Where | Mechanism |
|---|---|---|---|
| registries | `proxy.ttl` = 168h (`ci_cache_registry_proxy_ttl`) | `registry/*.yml` | Distribution's scheduler deletes expired proxied content (needs `storage.delete.enabled`, set) |
| registries | 200 GiB Docker Hub / 100 GiB ghcr (`ci_cache_prune_targets`) | `ci-cache-prune` | daily: past the cap, stop the service, empty its storage, start it |
| Verdaccio | uplink `maxage` = 10m (metadata only; tarballs never expire in Verdaccio) | `verdaccio/config.yaml` | Verdaccio |
| Verdaccio | 50 GiB (`ci_cache_prune_targets`) | `ci-cache-prune` | daily empty-past-cap, service stopped meanwhile |
| proxpi | `PROXPI_CACHE_SIZE` = 50 GiB (`ci_cache_pypi_cache_size_gb`); index TTL 1800 s | compose env | proxpi evicts least-frequently-used files itself |
| Athens | 50 GiB (`ci_cache_prune_targets`); Athens has no size limit | `ci-cache-prune` | daily empty-past-cap, service stopped meanwhile |
| Reposilite `maven-central` | storage `quota` = 100GB (`ci_cache_maven_central_quota`; refuses new files when full) and 80 GiB prune cap | shared config + `ci-cache-prune` | prune empties the repo dir before the quota is reached; Reposilite keeps running and refetches |
| Reposilite `releases`, `snapshots` | `quota` = 100% (unlimited); **never pruned** | shared config | hosted data, the only copy |
| downloads (nginx) | `proxy_cache_path max_size=100g inactive=30d`; `proxy_cache_valid 200 30d` | `nginx/downloads.conf` | nginx's cache manager removes least recently used data |

`ci-cache-prune --dry-run` prints usage against every cap without changing anything;
`journalctl -u ci-cache-prune` shows what the timer did. The script refuses any
path outside `ci_cache_data_root`. Emptying a cache is safe by construction: every
listed path refills from upstream on the next request.

## Secrets

| Vault variable | Mapped to (group_vars/head.yml) | Use |
|---|---|---|
| `vault_ci_cache_reposilite_admin_token` | `ci_cache_reposilite_admin_token` | Reposilite manager token `admin` (dashboard login, token API) |
| `vault_ci_cache_reposilite_deploy_token` | `ci_cache_reposilite_deploy_token` | token `deploy`: read+write on `/releases/` and `/snapshots/` |

The role asserts both before writing anything and refuses empty values, values
shorter than 16 characters, and `dummy`/`CHANGE-ME`/`CHANGE_ME`. Generate with
`openssl rand -hex 24`, add with `ansible-vault edit group_vars/all/vault.yml`.
Reposilite stores only BCrypt hashes, so these cannot be read back from the host
(no `vault-recover.py` entry): a lost value is replaced by setting a new one and
re-running `--tags ci_cache`, which re-creates the token.

How the tokens are made (`tasks/reposilite_tokens.yml`): if the vault admin token
does not authenticate (`GET /api/auth/me`), Reposilite is started once with its
documented `--token name:secret` temporary manager token (random, throwaway, in a
0600 compose override that is deleted again), the persistent `admin` token is
`PUT /api/tokens/admin`, and Reposilite is recreated without it. The `deploy`
token is (re)created with the admin token whenever it does not authenticate or its
routes differ from `ci_cache_reposilite_deploy_routes`. Steady state: no restart,
no secret on any command line. The role finally checks that an anonymous `PUT` to
`/releases/` and `/snapshots/` is refused (401/403).

## Network

Published ports bind 192.168.5.31 only (`scripts/test-ci-cache.sh` fails on any
other binding), so nothing listens on the campus address. The head's `cluster`
firewalld zone (bound to the fabric NIC) lists 18590-18596/tcp in
`head_cluster_zone_ports`; converge it with `--tags head` (firewall). Docker's own
NAT rules handle published ports, so the bind address, not the zone, is the
control that matters; the zone entries document intent and cover non-Docker paths.
The public name goes through the host nginx (443) like every other vhost; it does
not serve `/maven-central/` (403), so it is not an open proxy of Maven Central.

## Rollout (first time) and rebuild on a fresh head

Order matters for the public name: a vhost naming a missing certificate fails
`nginx -t`, and the nginx role refuses to ship conf.d until every
`nginx_prereq_certs` lineage exists. Run each step with `--check --diff` first.

```bash
cd ansible
# 0. vault: both vault_ci_cache_reposilite_* values (see Secrets)
# 1. DNS A record maven.metabolomics.us -> 128.120.143.172 (controller's aws CLI)
ansible-playbook site.yml --tags ci_cache_dns --limit kvm-node-12 --check
ansible-playbook site.yml --tags ci_cache_dns --limit kvm-node-12
dig +short maven.metabolomics.us
# 2. certificate (HTTP-01 via the default server's webroot), then the vhost
ansible-playbook site.yml --tags certbot --limit kvm-node-12
ansible-playbook site.yml --tags nginx --limit kvm-node-12
# 3. firewall entries (head role) and the caches
ansible-playbook site.yml --tags firewall --limit kvm-node-12
ansible-playbook site.yml --tags ci_cache --limit kvm-node-12 --check --diff
ansible-playbook site.yml --tags ci_cache --limit kvm-node-12
ansible-playbook site.yml --tags ci_cache --limit kvm-node-12   # A1: changed=0
```

Fresh head: the data on BeeGFS survives (`/mnt/beegfs/ci-cache`, including
Reposilite's DB, its tokens and the hosted `releases`/`snapshots`). Rebuild with
the full `site.yml` (BeeGFS client mounted first: the role checks `/mnt/beegfs` is
`beegfs` and stops otherwise) or the steps above. The role re-creates
`/opt/ci-cache`, fixes ownership of the data dirs, starts the project and
re-establishes the tokens if they no longer authenticate. If BeeGFS data is lost,
everything except `releases`/`snapshots` refills by itself; those two are restored
from the gose Nexus 2 export / their backup (A12).

## Verify each cache

From a compute node (or the head). Each check: the second fetch must not go
upstream, and the object must be on disk.

```bash
C=192.168.5.31
# health (what the role's last task probes)
for u in 18590/v2/ 18591/v2/ 18592/-/ping 18593/health 18594/healthz 18595/api/status/health 18596/healthz; do
  curl -fsS -o /dev/null -w "%{http_code} $u\n" "http://$C:$u"; done

# Docker Hub (A2) and ghcr (A3): pull twice; the blob lands in storage once
docker pull $C:18590/library/alpine:3.21 && docker rmi $C:18590/library/alpine:3.21 && docker pull $C:18590/library/alpine:3.21
ls /mnt/beegfs/ci-cache/registry-dockerhub/docker/registry/v2/repositories/library/alpine
docker pull $C:18591/<owner>/<image>:<tag>
ls /mnt/beegfs/ci-cache/registry-ghcr/docker/registry/v2/repositories/
cd /opt/ci-cache && docker compose logs registry-dockerhub | grep -i alpine

# npm (A4)
npm_config_registry=http://$C:18592/ npm pack left-pad@1.3.0
ls /mnt/beegfs/ci-cache/verdaccio/data/left-pad/

# PyPI (A5): one upstream fetch in the proxpi log, file in the cache dir
pip download --no-deps -d /tmp/p --index-url http://$C:18593/index/ --trusted-host $C six==1.16.0
ls /mnt/beegfs/ci-cache/proxpi/; docker compose -f /opt/ci-cache/docker-compose.yml logs proxpi | tail

# Go (A6)
GOPROXY=http://$C:18594 GOMODCACHE=$(mktemp -d) go mod download -json golang.org/x/text@v0.14.0
find /mnt/beegfs/ci-cache/athens/storage -path '*golang.org/x/text*' | head

# Maven (A7): with the mirror block above in /tmp/s.xml
mvn -s /tmp/s.xml dependency:get -Dartifact=junit:junit:4.13.2
ls /mnt/beegfs/ci-cache/reposilite/repositories/maven-central/junit/junit/4.13.2/

# Plain downloads (A8): MISS then HIT, checksum equals nodejs.org's SHASUMS
F=node-v22.23.4-linux-x64.tar.xz
for i in 1 2; do curl -s -o /tmp/$F -D - http://$C:18596/nodejs/v22.23.4/$F | grep -i x-cache-status; done
curl -s https://nodejs.org/dist/v22.23.4/SHASUMS256.txt | grep " $F$"; sha256sum /tmp/$F
# GitHub release asset (redirect followed and cached)
curl -s -o /tmp/jq -D - http://$C:18596/github/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64 | grep -i x-cache-status

# Public lab repo (A13): anonymous read works, anonymous deploy is refused
curl -sI https://maven.metabolomics.us/releases/ | head -1
curl -s -o /dev/null -w '%{http_code}\n' -X PUT --data x https://maven.metabolomics.us/releases/x/y/1/y-1.txt   # 401
curl -s -o /dev/null -w '%{http_code}\n' https://maven.metabolomics.us/maven-central/   # 403
```

The downloads config (node tarball MISS→HIT with matching SHA-256, GitHub release
redirect followed and cached, `index.json` BYPASS, POST refused) was exercised
with a local nginx before the first deploy; the live checks above still have to be
run on the head (ACCEPTANCE A2-A8 stay open until they are).

## Operating it

```bash
cd /opt/ci-cache
docker compose ps                      # all 7 healthy
docker compose logs -f <service>
ci-cache-prune --dry-run               # usage vs caps
systemctl list-timers ci-cache-prune.timer
```

- Upgrading an image: change its tag in `ci_cache_images` (pinned tags only;
  `scripts/test-ci-cache.sh` refuses `latest`), converge `--tags ci_cache`; compose
  recreates that service only.
- Invalidating one PyPI project's index: `curl -X DELETE http://192.168.5.31:18593/cache/<project>`
  (proxpi README).
- Emptying a cache by hand: `docker compose stop <svc>`, delete the contents of its
  data dir (never `reposilite/repositories/releases|snapshots`), `docker compose up -d --wait <svc>`.
- Changing Reposilite repositories: edit `templates/reposilite-shared.json.j2`
  and converge (Reposilite is recreated; it reads the file at start).
- Static checks: `bash scripts/test-ci-cache.sh` (part of `make test`).

## Maven repositories (Reposilite) and the gose port

| Repo | Kind | Contents |
|---|---|---|
| `releases`, `snapshots`, `thirdparty` | hosted | the lab's artifacts, ported path-for-path from gose's Nexus 2 (2026-12-11: 1,525 + 4,360 files byte-identical) |
| `legacy` | hosted, no redeploy | gose's local copies from its non-central proxies (bintray, jcenter, sonatype, spring, grails, rubygems, ...), several of which no longer exist upstream |
| `maven-central` | proxy, stores | cache of Maven Central; the only repo `ci-cache-prune` may empty |
| `public` | aggregate | resolves `releases`, `snapshots`, `thirdparty`, `legacy`, `maven-central`, then the live gose upstreams (`ci_cache_maven_public_remotes`); replaces gose's `public` group |

CI resolves everything through `public` (`roles/woodpecker/templates/m2-settings.xml.j2`,
`mirrorOf *`). `/public/` and `/maven-central/` return 403 on the public name because
both reach Maven Central through this server; outside users read the hosted repos.

Deploy: server id `fiehnlab-maven`, user `deploy`, password = the vault deploy token,
URL `https://maven.metabolomics.us/releases` (or `/snapshots`). POMs that still deploy to
gose keep working with server ids `releases`/`snapshots` until they are moved.

Re-running the port (idempotent; skips identical files, then verifies every file):
the gose inventory is a crawl of `http://gose.fiehnlab.ucdavis.edu:55000/content/repositories/<repo>/`;
the data itself lives on BeeGFS (`/mnt/beegfs/ci-cache/reposilite`) and survives a head rebuild.

## Limits to know about

- **Cache outage during an agent's life.** Each agent probes the caches once at
  start (woodpecker-slurm `bin/wpci-agent`) and its steps inherit those settings
  for the whole allocation (up to 13 h). If a cache goes down later, Go falls back
  (`GOPROXY=...,direct`) but npm, pip/uv and Maven steps fail until the cache is
  back (`restart: unless-stopped` + healthchecks) or the agent is replaced. A cache
  that is down when an agent starts is simply not used.
- **Maven has no fallback at all:** CI's `m2-settings.xml` mirrors everything to
  `/public`, so Reposilite is on the critical path for Maven builds, as gose was.
- **gose deploy credentials** are kept verbatim for POMs that still deploy there;
  the snapshots password is a default-style word. Move those POMs to
  `fiehnlab-maven` / `https://maven.metabolomics.us` and then retire gose.
