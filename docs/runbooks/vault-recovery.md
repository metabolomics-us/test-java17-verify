# Recovering the ansible vault

`ansible/group_vars/all/vault.yml` is encrypted with the password in
`~/.fiehnlab-vault-pass`. That file is loaded by **every play**, so without
the password ansible cannot parse the inventory and *nothing in this
repository can be converged* — not one role, not one host.

This happened on 2026-09-22: the original password left with a past
employee. The cluster kept running (converging is not required for that),
but the repository was effectively read-only until the vault was rebuilt.

**Losing the password is recoverable and should take about twenty minutes.**
It is written down here so it never becomes a crisis again.

## Why it is recoverable

Every secret in the vault is also deployed, in plaintext, on the running
head: in `slurmdbd.conf`, `connauthfile`, `grafana.ini`, `prometheus.yml`,
an exporter env file, two `/root/.ssh` private keys, an nginx include, and
the Woodpecker env files. The vault is a *copy*, not the only home.

**The one thing that would break this:** a secret that lives only in the
vault and is never written anywhere on a host. If you add one, either give
`vault-recover.py` an entry that reads it back from where it is deployed,
or accept that it must be regenerated and re-applied by hand.

## Procedure

1. **Read the secrets back off the head.** Needs root: the files are
   `0400`/`0600` and two are under `/root/.ssh`.

   ```bash
   scp ansible/scripts/vault-recover.py whiteale.fiehnlab.ucdavis.edu:/tmp/vr.py
   # umask in a subshell, because the redirect CREATES the file holding all
   # 17 secrets -- a later chmod leaves it world-readable in between.
   # `exit $rc` because otherwise ssh returns rm's status and the script's
   # "something was not recovered" exit code is thrown away.
   (umask 077; ssh whiteale.fiehnlab.ucdavis.edu \
       'sudo python3 /tmp/vr.py; rc=$?; rm -f /tmp/vr.py; exit $rc' \
       > /tmp/vault-plain.yml) || echo "INCOMPLETE -- see the report above"
   ```

   It prints YAML on stdout and a report on stderr showing only each
   value's length and a SHA-256 prefix. It exits non-zero and names
   anything it could not find — an incomplete vault converges empty
   secrets into live config, which several roles assert against.

2. **Choose a new password and encrypt.**

   ```bash
   (umask 077; openssl rand -base64 36 | tr -d '\n' > ~/.fiehnlab-vault-pass)
   ansible-vault encrypt --vault-password-file ~/.fiehnlab-vault-pass \
       --output ansible/group_vars/all/vault.yml /tmp/vault-plain.yml
   shred -u /tmp/vault-plain.yml
   ```

3. **Prove it before trusting it.** Two checks, because neither alone is
   enough.

   **3a. Every value matches what is deployed.** This catches a bad regex,
   a truncated read, a transcription slip — and it covers all seventeen,
   including the ones the converge cannot show you (below).

   ```bash
   (umask 077; ansible-vault view ansible/group_vars/all/vault.yml > /tmp/vault-check.yml)
   # re-run the recovery and compare, name by name, hash by hash
   (umask 077; ssh whiteale.fiehnlab.ucdavis.edu \
       'sudo python3 /tmp/vr.py 2>/dev/null' > /tmp/vault-again.yml)
   # assignment lines only: both files carry their own comment headers
   diff <(grep -E '^[a-z_0-9]+: ' /tmp/vault-check.yml | sort) \
        <(grep -E '^[a-z_0-9]+: ' /tmp/vault-again.yml | sort) \
       && echo "IDENTICAL" || echo "DIFFERS -- do not converge"
   shred -u /tmp/vault-check.yml /tmp/vault-again.yml
   ```

   **3b. The rendered files match the running ones.** A check-mode
   converge, run ON the head so inventory `ansible_host` values render as
   themselves:

   ```bash
   ansible-playbook site.yml --limit head --check --diff \
       --tags monitoring,nginx,github,woodpecker
   ```

   **Read the task status, not the diff.** The tasks that place secrets
   (`grafana.yml`, `postgres_storage_exporter.yml`, the nginx bearer
   include, `warewulf.yml`) are `no_log: true`, so their diffs are
   censored — an operator looking for "a changed line assigning a secret"
   sees nothing and concludes wrongly. The signal is `changed:` versus
   `ok:` on those tasks: **`changed` on a `no_log` task means the value
   differs from what is deployed.** Expect some harmless `changed` results
   elsewhere (comment drift between deployed files and repo templates,
   file modes); judge each one.

   **Two secrets this run cannot reach.** `vault_slurmdbd_db_password`
   (`slurmdbd.conf`) and `vault_beegfs_conn_auth` (`connauthfile`) live
   under the `head`/`storage` tags, and the `head` play currently fails
   early on a dead BeeGFS yum mirror before reaching them. Until that is
   fixed they are covered by 3a only — which is why 3a is not optional.
   Getting either wrong is not subtle: slurmdbd will not start, and BeeGFS
   clients cannot authenticate to the mgmtd.

   **An independent cross-check** that does not depend on the vault being
   self-consistent: the recovered GitHub deploy key must be the key this
   repository actually trusts.

   ```bash
   (umask 077; ansible-vault view ansible/group_vars/all/vault.yml \
       | sed -n 's/^vault_github_deploy_key_b64: "\(.*\)"$/\1/p' \
       | base64 -d > /tmp/k)
   ssh-keygen -y -f /tmp/k | ssh-keygen -lf -   # fingerprint of the recovered key
   gh repo deploy-key list -R metabolomics-us/fiehnlab-slurm-cluster
   shred -u /tmp/k
   ```

   They must name the same `SHA256:` fingerprint.

4. **Do not rotate at the same time.** Recovery reproduces the values the
   cluster already runs on, so merging changes nothing operationally.
   Rotating a secret is a separate, deliberate change with its own blast
   radius (slurmdbd and BeeGFS in particular will not survive a mismatch).

## Keeping the password

There is no team password manager here, and the team is one person, so
"store it in two places" is thin protection — both places are the same
person's machine. The real protection is the procedure above: the password
is not load-bearing, because the secrets can always be read back off the
running system.

Still worth doing, cheaply: keep a copy of `~/.fiehnlab-vault-pass`
wherever your laptop's own backups go, so a disk failure does not even
cost you the twenty minutes.

## Inventory of what the vault holds

Seventeen values. The nine `woodpecker_*` names are **not** `vault_`-prefixed
— the role reads them directly, so a grep for `vault_` misses them, which
is exactly how they were nearly left out of the 2026-09 rebuild. See
`ansible/group_vars/all/vault.yml.example` for the annotated list, and
`ansible/scripts/vault-recover.py` for where each one is deployed.
