# Woodpecker forward-auth: shared forge token

This runbook covers the shared GitHub token that backs forward-auth on
`ci.metabolomics.us`. It is a **scoped, least-privilege** token used by the
Woodpecker **server** for forge-backed operations on behalf of forward-auth
users who have no personal GitHub credential. It is **never** a personal,
whole-lab token, and it is **never** committed or echoed.

> Context: forward-auth is a **fork** feature. `WOODPECKER_FORWARD_AUTH`,
> `WOODPECKER_FORWARD_AUTH_HEADER` and `WOODPECKER_FORWARD_AUTH_FORGE_TOKEN` are
> not upstream options. Checked against the pinned build: `cmd/server/flags.go`
> at tag `v3.20.1` — the version `woodpecker_version` pins — lists the server's
> auth flags as `forge-oauth-client`, `forge-oauth-secret`, `forge-oauth-host`,
> `session-expires`, `authenticate-public-repos` and `prometheus-auth-token`, and
> the word "forward" does not appear in that file, and none of the three
> `WOODPECKER_FORWARD_*` names exists anywhere in the `v3.20.1` tree
> (`grep -rl 'WOODPECKER_FORWARD_' --include='*.go' --include='*.md' .`: 0 files,
> same at `v3.18.1`). The bare word "forward" does occur elsewhere in Go source in
> unrelated senses (7 files at `v3.20.1`, e.g. `cmd/server/server.go`), which is why
> the assertion is made on the option names: `scripts/test-woodpecker-env-options.sh`
> fails if any of the three ever appears in the captured fixture.
> `scripts/test-woodpecker-env-options.sh` asserts that absence from the captured
> option fixture on every run, so if upstream ever adopts it, the gate says so.
> And the build in use is the official image: `woodpecker_server_image` pins digest
> `0f31560e29d6…` (`v3.20.1`), whose amd64 image config has entrypoint
> `/bin/woodpecker-server`. The nginx vhost already sets `X-Auth-Request-Email`
> from oauth2-proxy on the `/` location, which is the trust boundary; the server
> has to be built to read it.
>
> The fork checkout named here lives on whiteale under
> `/home/wohlgemuth/IdeaProjects/woodpecker-forward-auth` (branch
> `feat/forward-auth`). It is not in any org the CI credentials can see, so
> confirm it is still there before planning a build; if it is gone, the branch
> must be reconstructed against the pinned version before forward-auth can be
> switched on at all.
>
> **Checked 2026-11-17: it is gone.** See "Is the fork recoverable?" below. The
> rest of this runbook stays valid as the specification for that reconstruction.

## Is the fork recoverable? No (checked 2026-11-17)

The question the context block above left open -- "confirm it is still there
before planning a build" -- has now been answered, and the answer is no:

* `ssh whiteale.fiehnlab.ucdavis.edu` (the `woodpecker-ci` host in `~/.ssh/config`,
  128.120.143.172) reaches the box, and
  `/home/wohlgemuth/IdeaProjects/woodpecker-forward-auth` **does not exist**.
* No remnant elsewhere on that host: `find / -maxdepth 5 -name "*forward-auth*"`
  (excluding `/proc`, `/sys`) returns nothing, and there is no
  `~/woodpecker*`, `/opt/woodpecker*` or `/usr/local/src/woodpecker*` checkout.
* No repository either: nothing in the org, and no fork of Woodpecker under the
  owning user. There is nothing to re-clone or to `git fetch` a branch from.
* Upstream still cannot substitute for it. Re-checked on `woodpecker-ci/woodpecker`
  `@main` today: `server/forge/github/github.go` fetches (HTTP 200) with zero
  occurrences of "forward", and `docker-compose.example` has zero -- consistent
  with the `v3.20.1` check recorded above. An upgrade will not deliver this.
* What runs in production is the stock build: `woodpecker-server.service` is
  `active` and its `ExecStart` is
  `/usr/bin/apptainer --silent run --containall --no-home
  /var/lib/woodpecker/images/woodpecker-server-0f31560e29d6.sif` -- the pinned
  official `v3.20.1` image as an SIF. So the server has never had the option, and
  `woodpecker_forward_auth` still defaults to `false` and is unset in
  `group_vars`.

So "enable forward-auth" decomposes into: re-implement the patch against the
pinned version, build an SIF from it, and only then follow the steps below.
That is a Go change to the component that decides who may act as whom, and it
wants its own review -- it is not a runbook edit, and it should not be attempted
as a side effect of something else.

## The boundary itself is enforced (and why it looks like it is not)

The nginx side is deployed and working, and a probe of it is misleading enough to
be worth writing down. An anonymous `GET https://ci.metabolomics.us/` returns
**HTTP 200 with an HTML body**, which at a glance looks like an unauthenticated
CI UI. It is not:

* the body is oauth2-proxy's sign-in page -- `<title>Sign In</title>`,
  "Sign in with OpenID Connect", the OAuth2 Proxy logo, 8.5 kB, and **zero**
  references to the Woodpecker SPA bundle;
* the cause is `error_page 401 = /oauth2/sign_in` inside `location /`: the bare
  `=` means the status comes from whatever the handler for `/oauth2/sign_in`
  returns, and that page returns 200. The internal redirect happened; only the
  code differs from what one expects;
* the deployed `nginx -T` for `server_name ci.metabolomics.us` matches the repo:
  `location /` carries `auth_request /oauth2/auth`, `auth_request_set $email`,
  and `proxy_set_header X-Auth-Request-Email $email`, while `/api/` and
  `/proto.` are deliberately left unauthenticated for webhooks and agents;
* the API is closed: anonymous `/api/repos` and `/api/user` both return 401
  `User not authorized`, so the server is not in open-access mode and nothing
  behind that sign-in page is reachable.

Judged on responses alone, `200 + HTML` was the wrong signal to trust here; the
body and `/api/*` are the signal. Worth re-checking this way if the CI UI ever
seems "open".

## Why a scoped token (not the personal one)

The shared token is effectively a service account: anyone who can authenticate
via Cognito can exercise its GitHub permissions through the server. A personal
token with whole-lab access is far too broad. Scope it to only the
repositories CI builds, and to only the permissions the server actually calls.

## Required permissions (derived from the forge client)

The server's GitHub client (`server/forge/github/github.go`) calls these APIs,
which map to these **fine-grained** permissions:

| Forge operation | GitHub API | Fine-grained permission |
|---|---|---|
| repo list / get / branches | `GET /user/repos`, `/repos/{owner}/{repo}`, `/branches` | **Contents** (Read) — metadata is always on |
| read file contents | `GET /repos/{owner}/{repo}/contents` | **Contents** (Read) |
| create/list/delete webhooks | `/repos/{owner}/{repo}/hooks` | **Webhooks** (Read and write) |
| commit status | `POST /repos/{owner}/{repo}/statuses/{sha}` | **Commit statuses** (Read and write) |
| deployment status | `POST /repos/{owner}/{repo}/deployments/{id}/statuses` | **Deployments** (Read and write) |
| pull request list | `GET /repos/{owner}/{repo}/pulls` | **Pull requests** (Read) |
| user / org membership | `GET /user`, `/user/emails`, `/user/orgs` | **Account** (read) + **Organization members** (read) |

Minimum set to enable (read = "read-only", write = "read and write"):

- **Contents**: Read
- **Webhooks**: Read and write
- **Commit statuses**: Read and write
- **Deployments**: Read and write
- **Pull requests**: Read
- **Account**: Profile (read) + Email addresses (read)

**Repository access:** select **Only select repositories** and choose the
repositories CI actually builds (the `fiehnlab*` CI repos). Do not grant
all-repository access.

> Note: cloning on the agents uses the separate existing
> `woodpecker_forge_token` (clone/contents credential). This forward-auth
> token is for the server's API operations; if you want a single token, the
> forward-auth token with Contents(Read) also covers cloning.

## Important: how the token must be created

GitHub does **not** allow creating fine-grained (or classic) personal access
tokens via the REST API — they can only be created in the web UI. So the token
is created by you in the UI; the server never sees the token value except as a
one-time `-e` at converge time.

1. GitHub → **Settings** (your avatar) → **Developer settings** →
   **Personal access tokens** → **Fine-grained tokens** → **Generate new token**.
2. **Resource owner:** the GitHub org that owns the CI repositories.
3. **Repository access:** *Only select repositories* → pick the CI repos.
4. **Permissions:** set the minimum set above.
5. **Expiration:** a short lifetime (e.g. 30–90 days) and note the renewal date.
6. **Generate** and copy the token **once**.

## Secure storage (never committed)

The token is supplied at converge time like the other CI secrets. It is not in
the repo, not in the web UI, not in git history:

```bash
# from a control host with the vault, converge the woodpecker role:
ansible-playbook site.yml \
  --tags woodpecker \
  -e woodpecker_forward_auth=true \
  -e woodpecker_forward_auth_forge_token='<the-scoped-token>'
```

The role asserts that a forge token is present whenever
`woodpecker_forward_auth` is enabled (it fails rather than writing a blank),
and writes `WOODPECKER_FORWARD_AUTH_FORGE_TOKEN` into
`/etc/woodpecker/server.env` with mode `0600` owned by the `woodpecker` user.

## Symptom: "Cognito is broken" — users are shown the GitHub login page

This is the most common way forward-auth failure presents, and Cognito is usually
innocent. oauth2-proxy can be signing users in correctly while Woodpecker still
bounces them to its own forge login, because the server was built without the
forward-auth flags and therefore ignores every setting written into
`/etc/woodpecker/server.env`. The unit starts clean and says nothing.

Order the checks so the cheapest, most likely cause comes first:

```bash
# 1. Is forward-auth even switched on?
sudo -n grep -c FORWARD_AUTH /etc/woodpecker/server.env        # 0 = off; the login page is expected

# 2. If on: can the build that runs actually honour it? (ask the build, not the docs)
sudo -n /usr/local/bin/woodpecker-server-capability.sh --run \
    /usr/bin/apptainer exec --containall --no-home \
    "$(ls /var/lib/woodpecker/images/woodpecker-server-*.sif | head -1)" /bin/woodpecker-server
#   supported: ...            the build can do it
#   missing: forward-auth ...  official build: it ignores WOODPECKER_FORWARD_AUTH
#   cannot-judge: ...          the ask failed (wrong binary, no help output) — fix that first

# 3. Only then look at oauth2-proxy and Cognito.
sudo -n systemctl is-active oauth2-proxy-ci
journalctl -u oauth2-proxy-ci --since '-15 min' --no-pager | tail -30
```

Two traps that send the search the wrong way:

* **A 500 on `/oauth2/callback` is normal for a failed token exchange** in
  oauth2-proxy 7.x (it replies `Internal Server Error` for every exchange error,
  including upstream 4xx), and it can arrive in well under a second. It does not
  by itself mean AWS or the network was involved — read the proxy's own log lines
  (`Error redeeming code ...`, `Internal error authenticating ...`) before
  believing the latency.
* **A headered curl to `/api/*` is not a test of the login flow, and on this
  vhost it was a hole.** `/api/` carries no `auth_request` — GitHub webhooks
  arrive with no session, so gating that location stops every build from ever
  triggering — which means it reaches Woodpecker anonymously no matter what the
  caller claims. It also forwarded client-supplied identity headers untouched,
  and a forward-auth build reads `X-Auth-Request-Email` as proof of who the
  caller is: `POST /api/user/token` would then mint an API token for whichever
  user the request named. The vhost now clears those headers in every location
  that cannot authenticate (`proxy_set_header X-Auth-Request-<name> ""`), and
  `location /` sets the real value from oauth2-proxy's answer to `auth_request`,
  so only someone who passed Cognito can present an identity.
  `scripts/test-ci-vhost-identity-headers.sh` fails if either half drifts. To
  judge behaviour rather than headers, use `/api/user`: it sits behind
  `session.MustUser()`, so it answers 401 without a Woodpecker session.

## Enable + verify

1. Deploy the vhost clearing first. Converge the current `main` (or this branch)
   so `/api/` stops forwarding caller-supplied `X-Auth-Request-*` headers.
   Enabling forward-auth on a vhost that still passes them through makes the
   unauthenticated `/api/` location an identity chooser — see the trap above.
2. Build the **fork** for the pinned version and put it in front of the server:
   native — install it as `/usr/local/bin/woodpecker-server` and set
   `woodpecker_runtime: native`; Apptainer — build an image whose entrypoint is
   `/bin/woodpecker-server` and pin it by digest in `woodpecker_server_image`.
   Never a tag: the digest is what makes "which build served CI that night"
   answerable.
3. Converge with `woodpecker_forward_auth=true` and the token as above. The role
   asks the build that will actually run for its own flag list
   (`roles/woodpecker/files/woodpecker-server-capability.sh`) before it writes
   anything, and refuses to converge if that build cannot honour the setting —
   an enabled flag on a build that ignores it is the silent failure above.
4. Verify:
   - `curl -sI https://ci.metabolomics.us/` with a Cognito cookie → `307`
     to `/forward-auth` → session set, redirect to `/`, **no GitHub login**.
   - As a forward-auth user: repo list loads, webhooks present on CI repos,
     commit statuses appear on pipelines, and `git clone` of a CI repo works.
   - `sudo -u woodpecker grep -c FORGE_TOKEN /etc/woodpecker/server.env` → 1
     (never print the value).

## Rotation / revocation

- Revoke: delete the fine-grained token in GitHub → forward-auth forge ops
  immediately fail (401), personal-token users are unaffected.
- Rotate: create a new fine-grained token, re-converge with the new value, then
  delete the old one. Update the expiration reminder.
