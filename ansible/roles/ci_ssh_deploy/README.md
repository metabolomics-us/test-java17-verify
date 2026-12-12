# ci_ssh_deploy

Push-to-main deploys over SSH, for any host and any service. The last step of a
repo's Woodpecker push-to-main pipeline runs

    ssh <account>@<host> deploy <40-hex sha>

with a key that can do nothing else. This host then checks with GitHub that the
sha is on the repo's default branch (or the service's `branch`) and that its
required CI context is green,
queues behind a running deploy of the same service, and runs the host's own
deploy command with the sha. ssh's exit status, and so the CI step, is the
deploy's result.

It generalizes the seven whiteale `<id>_deploy` roles (studyinterface_deploy is
the closest): same dedicated account, `restrict,from=,command=` key, request
script that accepts only `deploy <sha>`, one sudoers entry. What it does not do
is the deploy itself: building, health-gating and rolling back stay in the
service's own `command`.

## What it installs

Nothing at all while `ci_ssh_deploy_services` is empty (the default). Otherwise:

Once per host:

| Path | What |
|---|---|
| `/usr/local/bin/ci-deploy-request` | the forced command (`files/ci-deploy-request`) |
| `/usr/local/sbin/ci-deploy-run` | the verifier and runner (`files/ci-deploy-run`) |
| `/etc/ci-deploy/` | one conf file per service |

Per service:

| What | Detail |
|---|---|
| account | `<id>-deploy` by default: system user, locked password, bash, home `/var/lib/<account>-home` with a root-owned `~/.ssh`. With `create_account: false` the account must exist and only its key is managed. |
| one authorized key | `restrict,from="<from>",command="/usr/local/bin/ci-deploy-request <id>" <pubkey>`, `exclusive: true`: any other key on the account is removed. Not installed while `pubkey` is empty. |
| `/etc/ci-deploy/<id>.conf` | root, 0644, shell-quoted `KEY=VALUE`: `ID REPO BRANCH CONTEXT RUN_AS COMMAND LOCK_WAIT TOKEN_FILE TOKEN_COMMAND` and `ENV_<name>` per `env` entry |
| `/etc/sudoers.d/ci-deploy-<id>` | `<account> ALL=(root) NOPASSWD: /usr/local/sbin/ci-deploy-run <id> [0-9a-f]x40`, `visudo`-validated; only when `run_as` differs from `account` (removed otherwise) |
| Warewulf guard | only with `ci_ssh_deploy_warewulf_guard: true` (whiteale nodes): root-owned `~/.ssh/config` so `/etc/profile.d/ssh_setup.sh` cannot add an unrestricted `~/.ssh/cluster` key; removes one already minted |

The host needs `bash curl flock logger python3 runuser` (checked, not installed).

## Variables

| Variable | Default | Meaning |
|---|---|---|
| `ci_ssh_deploy_services` | `[]` | the services, below |
| `ci_ssh_deploy_from` | `128.120.143.36/32,128.120.143.172/32,169.237.233.0/24` | CI egress addresses for `from=` (see the comment in `defaults/main.yml`: the two whiteale addresses measured 2026-12-11, hive documented but not measured; whiteale targets reached over the fabric add `192.168.5.0/24` via `from`) |
| `ci_ssh_deploy_warewulf_guard` | `false` | lay down the Warewulf ssh_setup.sh guard |
| `ci_ssh_deploy_lock_wait_seconds` | `1800` | default queue wait |

Each service:

| Key | Required | Meaning |
|---|---|---|
| `id` | yes | `[a-z0-9-]{1,24}` |
| `repo` | yes | GitHub `org/name` |
| `branch` | no | the branch the sha must be on (its head or an ancestor); default the repo's default branch. For repos that deploy from another branch (wcmc-data-portal deploys from `deploy`) |
| `context` | yes | commit-status context that must be `success`, e.g. `ci/woodpecker/push/ci`; from a workflow the deploy workflow `depends_on`, never the deploy workflow's own |
| `command` | yes | absolute path of the host's deploy command, run as `command <sha>` |
| `github_token_file` | one of the two | host path of a read-only GitHub token (repo contents + commit statuses read); root-only unless `run_as == account` |
| `github_token_command` | one of the two | instead of a token file: absolute path of a root-owned command that prints a short-lived token on stdout (wcmc-data-portal mints a GitHub App installation token per run); run as the verifier's user, output never printed |
| `pubkey` | no | public half of Woodpecker secret `<id>_deploy_ssh_key`; empty = no key yet |
| `account` | no | default `<id>-deploy` |
| `create_account` | no | default `true` |
| `run_as` | no | default `root`; equal to `account` = no sudo |
| `from` | no | overrides `ci_ssh_deploy_from` |
| `lock_wait_seconds` | no | overrides `ci_ssh_deploy_lock_wait_seconds` |
| `env` | no | dict exported to `command` |

Every value is validated (`tasks/validate.yml`) before anything is written; ids
and accounts must be unique (one account, one exclusive key).

Example (host_vars):

```yaml
ci_ssh_deploy_services:
  - id: console
    repo: metabolomics-us/inferweave-gateway
    context: ci/woodpecker/push/ci
    command: /usr/local/sbin/console-deploy
    github_token_file: /root/.config/herdr-engineering/secrets/GITHUB_DEPLOY_VERIFY_TOKEN
    pubkey: "ssh-ed25519 AAAA... woodpecker console deploy"
```

## What happens on a request

1. sshd runs `ci-deploy-request <id>` (the key's forced command). It accepts
   exactly `deploy <40 lowercase hex>` in `SSH_ORIGINAL_COMMAND`; anything else
   (extra words, spaces, short or uppercase sha, metacharacters, newlines, an
   unset command) exits **64** before any privileged step. Every request is
   logged with `logger -t ci-deploy` including `SSH_CLIENT`.
2. It runs `sudo -n /usr/local/sbin/ci-deploy-run <id> <sha>` (or the same
   without sudo when `run_as` is the account).
3. `ci-deploy-run` re-validates its arguments, loads the conf (refusing one that
   is not root-owned or is group/world-writable), and asks the GitHub REST API,
   with the token passed to curl as a config file on stdin (never in argv):
   - `GET /repos/{repo}` (token and repo readable, default branch);
   - `GET /repos/{repo}/compare/{sha}...{branch}` (`branch` from the conf, else
     the default branch): `identical` or
     `ahead` (the branch head has commits the sha lacks, so the sha is an
     ancestor of it) passes; `behind`, `diverged`, or a 404 for the repo just
     read refuses with **65**;
   - `GET /repos/{repo}/commits/{sha}/status`: `context` must be `success`,
     otherwise **66** (also when the context was never reported). Woodpecker
     posts commit statuses, so check-runs are not consulted.
   - Any API or token problem refuses with **69**: nothing is deployed unverified.
4. It queues on `flock -w LOCK_WAIT /run/ci-deploy/<id>.lock` (**67** on timeout;
   `~/.ci-deploy/` when it runs unprivileged as the account), then runs
   `command <sha>` as `run_as` (`runuser`) with the `env` values, and exits with
   the command's status. Every decision is printed (it reaches the CI log) and
   logged.

Exit codes: 0 deployed, the command's own status when it fails, 64 bad request,
65 not on the default branch, 66 CI not green, 67 lock timeout, 69 could not verify.

Known limits:

- Verification happens before the lock, as specified. Two quick merges whose
  deploy steps arrive out of order deploy in arrival order, so the older commit
  can land last. A `command` that should only ever move forward must check that
  itself (studyinterface_deploy's run script answers "superseded" for a sha
  behind the tip).
- Removing a service from the list leaves its files; delete the account, conf
  and sudoers drop-in by hand or with a one-off play.

## The CI side

`docs/deploy-over-ssh/woodpecker-step.md`: the Woodpecker workflow template
(push to main only, `depends_on` the test workflow, key from the secret
`<id>_deploy_ssh_key`, pinned host key). Woodpecker 3.20.1 cannot restrict a
secret to a branch, which is why main-only is enforced here on the host. The CI
coordinator session creates the secrets.

## Tests

`scripts/test-ci-ssh-deploy.sh`: renders the real templates with the role's
defaults and vars, runs the validation tasks on good and hostile entries,
syntax-checks a play applying the role, writes the key with
`ansible.posix.authorized_key` into a temp file, shellchecks both scripts,
feeds `ci-deploy-request` valid and hostile `SSH_ORIGINAL_COMMAND`s, and runs
`ci-deploy-run` against the real GitHub API (when `gh` is authenticated) for a
green main commit, a branch-only commit, a main commit with a red context, an
unknown sha, a bad token and a held lock.

`DRY_RUN=1` makes both scripts print what they would run instead of running it;
only together with it, `CI_DEPLOY_CONF_DIR` and `CI_DEPLOY_LOCK_DIR` replace
`/etc/ci-deploy` and the lock directory. These exist for the test; sshd passes
neither variable to a forced command and sudo's env_reset drops them.
