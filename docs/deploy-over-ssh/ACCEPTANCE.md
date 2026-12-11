# Acceptance contract: every deploy runs from CI over SSH

Source: owner, 2026-12-10 "ok lets standardize this all our deploys work over ssh please";
decisions 2026-12-11: network path = firewall rules (fry), role lives here, side fixes approved.
Owner: Gert Wohlgemuth
Target: repo metabolomics-us/fiehnlab-slurm-cluster, branch feat/ci-ssh-deploy-role (shared role
`ci_ssh_deploy`); first migrations on futurama (repo metabolomics-us/futurama-cluster).
Reference to match: the seven whiteale `<id>_deploy` roles (studyinterface_deploy is the template):
dedicated user, `restrict,from=,command=` key, request script accepting only `deploy <40-hex sha>`,
one sudoers entry, host-side verification and rollback.

## Criteria

| # | Criterion | How it is verified | Status |
|---|---|---|---|
| A1 | Shared role `ci_ssh_deploy` creates, per service: a dedicated account, one exclusive key `restrict,from="<ci-runners>",command="/usr/local/bin/ci-deploy-request <id>"`, and nothing else that grants a shell | role test renders the authorized_keys line and asserts the exact options; check-mode run on a target shows only those files | open |
| A2 | The request script accepts exactly `deploy <40-hex sha>` and refuses everything else (empty, extra words, short sha, shell metacharacters) with a non-zero exit before any privileged step | test script feeding SSH_ORIGINAL_COMMAND cases to the rendered script; real SSH from a CI address with a refused command | open |
| A3 | The host verifies before deploying: the sha is on the repo's main and its required CI context is green; runs are queued (flock -w), never skipped | test against the real GitHub API: a green main commit passes, a non-main commit and a non-green commit are refused | open |
| A4 | Woodpecker step template: last step of the push-to-main pipeline, `when: event: push, branch: main`, pinned host key, deploy key from a secret, exit status of the host decides the step | template in docs + used by the first migrated repo; pipeline YAML lint passes | open |
| A5 | futurama console (inferweave-gateway) deploys from a real push-to-main pipeline over SSH (fry 2201) | pipeline log shows the host's "deployed <sha>"; `docker ps` on futurama shows that tag; /healthz reports it | open |
| A6 | A failed or refused deploy turns the pipeline red | a CI-address SSH request for a non-main sha exits non-zero; a pipeline whose deploy fails shows failure | open |
| A7 | The old pull timer is disabled but kept as a fallback for long CI outages | `systemctl is-enabled` = disabled, unit files present, documented re-enable command | open |
| A8 | futurama Rust gateway (InferWeave/inferweave) migrated the same way | as A5 for iw-llm-gateway | open |
| A9 | Migration list: every service from the 2026-12-10 inventory with mechanism, target, status | docs/deploy-over-ssh/MIGRATION.md reviewed against the inventory table | open |
| D1 | Ansible syntax/lint for changed roles and playbooks | `ansible-playbook --syntax-check` on the changed playbooks, the repo's lint step | open |
| D2 | All local tests pass | the repo's test scripts touched by the change, latest run after the last change | open |
| D3 | CI is green | `gh pr checks` on the last pushed commit, per repo | open |

## Invariants
- Deploys run from the CI main pipeline over SSH; no pull timers, no CI agents on production hosts.
- Keys are forced-command only; CI never gets a shell. `from=` lists only measured CI egress addresses
  (128.120.143.36 compute nodes, 128.120.143.172 head; hive 169.237.233.0/24 documented, unverified).
- Woodpecker secrets cannot be branch-filtered (v3.20.1): main-only is enforced on the host (sha on main + CI green).
- Woodpecker secrets and agent config belong to the CI coordinator session; ask it before creating secrets.
- Everything rebuildable from Ansible in this repo or futurama-cluster; no hand edits left undocumented.
- Never commit to main; branch, PR, review, CI green. No force-push. Real dependencies in tests, no mocks.
- Never print secrets; secrets live at fixed paths and are used by name.
- Merge canaries into main with merge commits (futurama pull-deploy ancestry).
- sudo only where the owner permitted it (futurama).

## Out of scope (this branch)
- AWS/GitHub Pages deploys (no SSH involved).
- go-modules and wcmc shell keys on hive (after maintenance ends 2026-12-14).
