# Woodpecker forward-auth: shared forge token

This runbook covers the shared GitHub token that backs forward-auth on
`ci.metabolomics.us`. It is a **scoped, least-privilege** token used by the
Woodpecker **server** for forge-backed operations on behalf of forward-auth
users who have no personal GitHub credential. It is **never** a personal,
whole-lab token, and it is **never** committed or echoed.

> Context: the fork at `/home/wohlgemuth/IdeaProjects/woodpecker-forward-auth`
> (branch `feat/forward-auth`) adds `WOODPECKER_FORWARD_AUTH` and
> `WOODPECKER_FORWARD_AUTH_FORGE_TOKEN`. The nginx vhost already sets
> `X-Auth-Request-Email` from oauth2-proxy on the `/` location, which is the
> trust boundary.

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

## Enable + verify

1. Build and install the **fork** binary on whiteale (the stock upstream binary
   has no `WOODPECKER_FORWARD_AUTH` support), then restart `woodpecker-server`.
2. Converge with `woodpecker_forward_auth=true` and the token as above.
3. Verify:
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
