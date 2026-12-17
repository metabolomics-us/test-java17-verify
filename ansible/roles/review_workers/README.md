# review_workers

The whiteale side of the always-on PR reviewer's fan-out. The coordinator
(`deploy/ci-review/always-on-review.py` in berlinguyinca/herdr-engineering,
`executor.kind: slurm`, today on bender) keeps listing PRs, claiming heads and
posting statuses; only the reviewer runs here, as Slurm jobs on the compute
nodes. The design, the coordinator config and the owner's enable steps are in
herdr-engineering `docs/operations/independent-ai-review.md`, "Fan-out to
whiteale, reviewer accounts and out of usage".

```
coordinator --ssh (one key, forced command)--> head: review-worker.py gate
   git push PR head ------------------------->   mirror (BeeGFS), refs/herdr-review/<id> only
   submit {model, prompts, account NAME} ---->   sbatch --partition low --mem ... --export NONE
                                                 compute node: review-worker.py run
                                                   checkout of the pinned commit into scratch (no .git,
                                                   symlinks as files), secret read by NAME (0600),
                                                   read-only claude, result.json (0600)
   status / result / cleanup <---------------
```

What the role lays down (only with `review_workers_enabled: true`; otherwise it
changes nothing):

- `claude` pinned by version and sha256 (from Anthropic's installer layout);
- `review-worker.py` pinned by herdr-engineering commit and sha256;
- `config.json` (0600): partition `low`, limits, allowed secret NAMEs, the head
  in `forbidden_hosts`;
- reviewer secrets from the vault (`vault_review_workers_secrets: {NAME: value}`),
  0600 in `~/.config/herdr-engineering/secrets` of the nodes' home; names not in
  the vault are left alone;
- the coordinator's public key with `restrict,command="... gate"`, written as the
  ONLY line of `/home/review-worker/.ssh/authorized_keys` (plus a root-owned
  `~/.ssh/config`, so Warewulf's `ssh_setup.sh` cannot mint an unrestricted key);
- an hourly `gc` cron (old job directories, stale jobs, unused mirror refs).

## The account

Everything runs as `review-worker`, a dedicated service account, not a person's:

- It is a `cluster_users` entry (`group_vars/all/users.yml`, uid/gid 1101, **no sudo**,
  `pubkeys: []`), the same pattern as `mosa-mcp`. `ansible-playbook site.yml --tags users`
  creates it on the head and, through the Warewulf `users` overlay (about 60 s), on every
  compute node with the same uid/gid. The role does not create it and stops if it is
  missing.
- `pubkeys` stays empty: the users role rewrites a non-empty list over `authorized_keys`
  on every converge, which is what deleted the gate key when it lived in a person's
  account. With an empty list that file is left to this role. `validate.yml` refuses a
  `review_workers_user` that is sudo or has pubkeys in `cluster_users`.
- The forced-command key logs in as this account, so untrusted PR content (the checkout
  the reviewer reads) never runs as a user with passwordless sudo.
- No Slurm association is needed: `slurm.conf` has no `AccountingStorageEnforce` and the
  partitions have no `Allow*` lists, so any uid the nodes know can `sbatch` on `low`
  (the same reason `mosa-mcp` has none, docs/runbooks/mcp-mosa.md).

## Enabling

1. `ansible-playbook site.yml --tags users` (account on head and nodes), wait ~60 s,
   check `ssh <node> id review-worker` shows uid 1101.
2. In `group_vars/head.yml`: `review_workers_enabled: true`,
   `review_workers_worker_ref` / `_sha256` (herdr-engineering commit and sha256 of
   `deploy/ci-review/review-worker.py`), `review_workers_allowed_secrets`,
   `review_workers_coordinator_pubkey` (bender `~/.ssh/herdr_review_gate.pub`),
   optionally `review_workers_from`.
3. Vault: `vault_review_workers_secrets: {NAME: value}` for those names.
4. `ansible-playbook playbooks/review-workers.yml --check --diff`, then without `--check`.
5. On the coordinator (bender) set `executor.slurm.host: review-worker@<whiteale head>`
   (the user is part of `host`, `[user@]host`), the `-i ~/.ssh/herdr_review_gate`
   key in `executor.slurm.ssh`, and `executor.kind: slurm`.

Paths: on the head `/home` is a bind mount of `/mnt/beegfs/home` when
`beegfs_storage_ready` is true (roles/head/tasks/beegfs.yml), and the nodes' `/home` is
that BeeGFS tree. Everything lives under `review_workers_home`
(`/mnt/beegfs/home/<user>`), which is the same directory on both either way.

Nothing here runs a review on the head: the gate only receives pushes, submits,
and reads results; a job that lands on a `forbidden_hosts` node refuses to run.

Test: `scripts/test-review-workers.sh` (validation with good and hostile values,
the rendered config and key options).
