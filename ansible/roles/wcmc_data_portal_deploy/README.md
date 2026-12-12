# wcmc_data_portal_deploy

Production deploys of `metabolomics-us/wcmc-data-portal` (the static client
portal: private S3 + CloudFront) from CI over SSH, on the whiteale head. It
replaces the repo's Woodpecker crons `deploy` and `auto-merge` (owner decision
2026-12-11: no CI timers, every deploy over SSH). The crons stay defined in
Woodpecker, switched off, and their pipeline files are gone from `deploy`, so
they cannot run anything.

## The path of one deploy

1. A pull request merges into `deploy` (GitHub-native auto-merge, armed by the
   author, once `ci/woodpecker/pr/ci` and `Opus agent review` are green).
2. The push runs `.woodpecker/ci.yml` (now on `push` to `deploy` as well) and,
   after it, `.woodpecker/deploy.yml`, which `depends_on` it. Its one step runs
   `ssh wcmc-data-portal-deploy@whiteale.fiehnlab.ucdavis.edu deploy <sha>` with
   the Woodpecker secret `wcmc_data_portal_deploy_ssh_key` and the head's
   pinned host key, and retries only exit 66 (Woodpecker releases a dependent
   workflow before it posts the gate's status).
3. On the head, `ci_ssh_deploy` (included by this role, service
   `wcmc-data-portal`): the key is `restrict,from="<CI egress>",command=...`;
   `ci-deploy-request` accepts only `deploy <40 hex>`; `ci-deploy-run` (root,
   through one sudoers entry) checks with the GitHub API that the sha is on
   `deploy` (`branch: deploy`) and that `ci/woodpecker/push/ci` is `success`,
   then queues on `flock`.
4. `/usr/local/sbin/wcmc-data-portal-deploy <sha>` (`files/`):
   - already tagged `deploy-*-<sha7>`: exit 0, nothing done;
   - not the current head of `deploy` (an older commit): "superseded", exit 0;
     the newer commit's pipeline deploys, and an older build never overwrites a
     newer one;
   - fetches that commit (git, depth 1, token in the environment, not argv),
     reads the Playwright image from the commit's `.woodpecker/ci.yml`;
   - runs the gates of the old `deploy.yml` in that image: `npm ci
     --ignore-scripts` (portal and `infra/auth`), `npm test`, `npm run build`,
     `npm run check:artifact`, `npm run test:e2e`;
   - uploads with `amazon/aws-cli` and the IAM user
     `wcmc-data-portal-woodpecker-deploy` (credentials file mounted read-only,
     never in the environment): `s3 sync dist/site` to the production bucket,
     the staff builder to `portals/builder.html`, CloudFront invalidation of
     `/` and `/index.html`;
   - tags the commit `deploy-<YYYYMMDD>-<HHMM>-<sha7>` (UTC) on GitHub, the
     repo's convention: the live version is the newest `deploy-` tag.

ssh's exit status is the deploy's, so a failed deploy turns the pipeline red:

| Exit | Meaning |
|---|---|
| 0 | deployed, already deployed, or superseded |
| 64 | bad request |
| 65 | sha not on `deploy` |
| 66 | `ci/woodpecker/push/ci` not green (CI retries this one) |
| 67 / 75 | queue wait exceeded |
| 69 | could not verify or not configured: token, AWS credentials, GitHub API, fetch, image |
| 70 | gates failed, nothing uploaded |
| 71 | upload or invalidation failed: production may be partly updated, redeploy |
| 72 | deployed, but the `deploy-` tag could not be created: create it by hand |
| 255 | ssh could not connect |

Logs: the CI step's output, plus `journalctl -t ci-deploy -t wcmc-data-portal-deploy`.

## What it installs

| Path | What |
|---|---|
| `/usr/local/sbin/wcmc-data-portal-deploy` | the deploy command |
| `/usr/local/sbin/wcmc-data-portal-github-token` | mints a one-hour installation token of the herdr-engineering GitHub App (App 5532935) for this repository only (contents write, statuses read, metadata read): JWT RS256 signed with openssl, `GET /repos/{repo}/installation`, `POST /app/installations/{id}/access_tokens`. Used by ci-deploy-run (`github_token_command`) and by the deploy (fetch, tag); prints only the token |
| `/etc/wcmc-data-portal-deploy/deploy.conf` | repo, branch, buckets, distribution, image, timeouts (no secrets) |
| `/var/lib/wcmc-data-portal-deploy/` | per-deploy build directories, removed after each run |
| `~root/.config/herdr-engineering/secrets/WCMC_DATA_PORTAL_DEPLOY_GITHUB_APP_KEY.pem` | 0600, copied on the head from `~wohlgemuth/.config/herdr-engineering/github-app/github-app.pem` (`remote_src`; never via the controller or the vault; the converge fails if the source is missing) |
| `~root/.config/herdr-engineering/secrets/WCMC_DATA_PORTAL_DEPLOY_AWS_CREDENTIALS` | 0600, from `vault_wcmc_data_portal_deploy_aws_access_key_id` / `_secret_access_key` |
| via `ci_ssh_deploy` | account `wcmc-data-portal-deploy`, its one key, `/etc/ci-deploy/wcmc-data-portal.conf`, `/etc/sudoers.d/ci-deploy-wcmc-data-portal`, the Warewulf guard |

The AWS credentials are written only from real vault values. Until they exist
the role reports which are missing and every deploy fails with exit 69: nothing
is ever deployed unverified or with made-up credentials. There is no long-lived
GitHub token anywhere.

## Owner actions

- **Vault**: `vault_wcmc_data_portal_deploy_aws_access_key_id` and
  `vault_wcmc_data_portal_deploy_aws_secret_access_key`, an access key of the
  existing IAM user `wcmc-data-portal-woodpecker-deploy` (added 2026-12-11).
  Rotate with `aws iam create-access-key --user-name
  wcmc-data-portal-woodpecker-deploy`, update the vault, apply, delete the old key.
- **GitHub App**: the herdr-engineering App must stay installed on
  metabolomics-us with access to wcmc-data-portal and grant Contents read/write
  and Commit statuses read. Its key on the head is the copy source.
- **AWS policy**: none needed. The IAM policy allows `var.ci_source_cidrs`
  (`128.120.0.0/16`), which contains the head's egress, 128.120.143.172.
- **Woodpecker secret** `wcmc_data_portal_deploy_ssh_key`: created by
  `woodpecker_deploy_repos` from `vault_wcmc_data_portal_deploy_ci_ssh_key`
  (events: push).

## Apply

From a checkout of main, on the controller:

    cd ansible
    ansible-playbook site.yml --limit head --tags wcmc_data_portal_deploy,woodpecker_deploy_repos --check --diff
    ansible-playbook site.yml --limit head --tags wcmc_data_portal_deploy,woodpecker_deploy_repos

## Run by hand (as root on the head)

    wcmc-data-portal-deploy <40-hex sha of the head of deploy>

It takes its own lock (`/run/wcmc-data-portal-deploy.lock`), so it queues
behind a CI deploy. To redeploy a commit that already carries a `deploy-` tag,
delete that tag first.

## Tests

`scripts/test-wcmc-data-portal-deploy.sh`: renders the conf and credentials
templates, runs `ci_ssh_deploy`'s validation and templates on this role's
service entry, shellchecks the deploy command, checks its argument handling,
and (with an authenticated `gh`) runs it in `DRY_RUN=1` against the real GitHub
API and repository: an already-deployed commit, a superseded one, one that is
not on `deploy`, and the head of `deploy` (real fetch and image detection).
`NO_PUBLISH=1` additionally runs the gates in Docker and stops before upload
and tag; it needs Docker, so it is a manual check on the head.
