# Woodpecker step: deploy over SSH on push to main

The CI half of a `ci_ssh_deploy` service (host half: `ansible/roles/ci_ssh_deploy`,
see its README). It is the **last** thing the push-to-main pipeline does: one
workflow, `.woodpecker/deploy.yaml`, that waits for the repo's test workflow and
then asks the target host, over a forced-command key, to deploy the pushed commit.
The host decides; the step's exit status is ssh's, which is the host's.

## The template

Copy it as `.woodpecker/deploy.yaml` and replace every `example`/`EXAMPLE` value.
The same file is `docs/deploy-over-ssh/woodpecker-deploy.example.yaml`;
`scripts/test-ci-ssh-deploy.sh` checks the two are identical and lints it with
`woodpecker-cli lint` when that is installed.

```yaml
# .woodpecker/deploy.yaml -- deploy EXAMPLE on every push to main, over SSH.
# Template from metabolomics-us/fiehnlab-slurm-cluster docs/deploy-over-ssh/woodpecker-step.md;
# replace every EXAMPLE / example value. The host side is the ci_ssh_deploy role.
when:
  - event: push
    branch: main

# The workflow whose commit status the host requires (the service's `context`,
# here ci/woodpecker/push/ci). depends_on makes that status final -- success --
# before this workflow starts; this workflow's own context is still pending
# while the step below runs, so it can never be the required one.
depends_on:
  - ci

skip_clone: true

steps:
  - name: deploy
    image: alpine:3.21
    when:
      - event: push
        branch: main
    environment:
      DEPLOY_KEY:
        from_secret: example_deploy_ssh_key
      DEPLOY_HOST: deploy-target.example.org
      DEPLOY_PORT: "22"
      DEPLOY_ACCOUNT: example-deploy
      # The target's host key, pinned (not a secret): `ssh-keyscan -p PORT HOST`,
      # checked against the host itself. Non-22 ports use "[host]:port ssh-ed25519 ...".
      DEPLOY_KNOWN_HOSTS: "deploy-target.example.org ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAMPLE"
    commands:
      - apk add --no-cache openssh-client
      - |
        set -eu
        umask 077
        d=$(mktemp -d)
        trap 'rm -rf "$d"' EXIT
        printf '%s\n' "$${DEPLOY_KEY}" > "$d/key"
        printf '%s\n' "$${DEPLOY_KNOWN_HOSTS}" > "$d/known_hosts"
        ssh -F /dev/null -i "$d/key" -o IdentitiesOnly=yes -o BatchMode=yes \
          -o UserKnownHostsFile="$d/known_hosts" -o StrictHostKeyChecking=yes \
          -p "$${DEPLOY_PORT}" "$${DEPLOY_ACCOUNT}@$${DEPLOY_HOST}" deploy "$${CI_COMMIT_SHA}"
```

What each part is for:

- `when: event: push, branch: main`, on the workflow and again on the step: the
  deploy runs only for pushes to main (a merged PR). Woodpecker does not run it
  for pull requests, tags or manual runs.
- `depends_on: [ci]`: the workflow named here (`.woodpecker/ci.yaml` in the
  example) must run on `push` to main too and must succeed first. Its commit
  status, `ci/woodpecker/push/ci`, is what the host requires (the service's
  `context`). Woodpecker posts one status per workflow; this deploy workflow's
  own status is still `pending` while the step runs, so it can never be the
  required context. A repo whose tests run only on `pull_request` has no push
  status to require: add `push` to its test workflow's `when` first.
- `DEPLOY_KEY: from_secret: <id>_deploy_ssh_key`: the private half of the key
  whose public half is the service's `pubkey`. It is written to a 0600 file in a
  private temp directory and removed when the step ends.
- `DEPLOY_KNOWN_HOSTS`: the target's host key as a plain, non-secret value, so
  `StrictHostKeyChecking=yes` pins it. Take it with `ssh-keyscan -p <port> <host>`
  and compare its fingerprint with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`
  on the host. A port other than 22 is written `[host]:port ssh-ed25519 ...`.
- `ssh ... <account>@<host> deploy "$CI_COMMIT_SHA"`: the only request the host
  accepts. `$$` keeps Woodpecker from substituting at compile time; the shell
  expands the variables at run time.
- The step fails when ssh exits non-zero: the host's deploy command failed, or
  the host refused (64 bad request, 65 not on main, 66 required context not green,
  67 lock timeout, 69 could not verify), or ssh could not connect (255).
- `image: alpine:3.21` + `apk add openssh-client` is for a Docker-backend agent.
  On the hive/whiteale exec backend `image:` names an executable on the agent:
  use `image: bash` (openssh is installed there), add the `labels:` the repo's
  other workflows use, and keep `skip_clone: true`.
- **Exec-backend workflows must also say `egress: whiteale`.** hive's compute
  nodes cannot open TCP to fry's CI forwards (fry:22, fry:2201, fry:2202 are
  unreachable from them; fry:443 works), so a deploy workflow that lands on a
  hive agent dies with ssh exit 255 and the host never sees a connection.
  Measured 2026-12-16 (agar pipeline 1651; before that, agar pipelines 1566 and
  1626 and inferweave-gateway 1365-1375 all failed the same way). Add to the
  workflow's `labels:`:

  ```yaml
  labels:
    cluster: hive
    backend: local
    egress: whiteale
  ```

  Only whiteale's failover pools (woodpecker-slurm `egress=whiteale`) run it,
  after their usual 120 s wait. Every accepted deploy on cubert and futurama
  came from 128.120.143.36, the whiteale compute egress. Fixing the route for
  hive instead means a hive-side or campus firewall change for outbound TCP to
  128.120.136.17 on 2201/2202 and an unmeasured hive egress address in `from=`.

## Why the host verifies main, not the secret

Woodpecker 3.20.1 secrets filter only by **event** and **plugin image**, never by
branch (verified in `pipeline/frontend/yaml/compiler/compiler.go`). A secret
available to `push` events is available to a push to *any* branch, and anyone
who can push a branch can write a workflow that prints or uses it. Main-only is
therefore enforced on the host, not in CI: `ci-deploy-run` refuses a sha that is
not on the repo's default branch (GitHub compare API) or whose required context
is not `success` (GitHub combined status), before anything is deployed. A leaked
key can at most redeploy a green commit of main, and only from the `from=`
addresses.

Give the secret the `push` event only (no `pull_request`, no `manual` unless the
host-side checks are acceptable for it) and no image filter for a plain
`commands:` step.

## Who creates what

- **Secrets** (`<id>_deploy_ssh_key`) are created by the CI coordinator session
  (it owns Woodpecker secrets and agent config), not by repo owners ad hoc. Ask it
  for the key pair: it stores the private half as the repo secret and hands back
  the public half for the service's `pubkey` in Ansible.
- **The host side** is an entry in `ci_ssh_deploy_services` for the target host,
  applied with Ansible (`ansible/roles/ci_ssh_deploy/README.md`).
- **The read-only GitHub token** the host verifies with lives at the service's
  `github_token_file` on the host (fixed-location secret file, root-only).
