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
   ssh whiteale.fiehnlab.ucdavis.edu 'sudo python3 /tmp/vr.py; rm -f /tmp/vr.py' \
       > /tmp/vault-plain.yml
   chmod 600 /tmp/vault-plain.yml
   ```

   It prints YAML on stdout and a report on stderr showing only each
   value's length and a SHA-256 prefix. It exits non-zero and names
   anything it could not find — an incomplete vault converges empty
   secrets into live config, which several roles assert against.

2. **Choose a new password and encrypt.**

   ```bash
   openssl rand -base64 36 | tr -d '\n' > ~/.fiehnlab-vault-pass
   chmod 600 ~/.fiehnlab-vault-pass
   ansible-vault encrypt --vault-password-file ~/.fiehnlab-vault-pass \
       --output ansible/group_vars/all/vault.yml /tmp/vault-plain.yml
   shred -u /tmp/vault-plain.yml
   ```

3. **Prove it before trusting it.** A check-mode converge must render every
   secret-bearing file with no diff on any secret line:

   ```bash
   # from the head, so inventory ansible_host values render as themselves
   ansible-playbook site.yml --limit head --check --diff \
       --tags monitoring,nginx,github,woodpecker
   ```

   Expect *some* diffs — comment drift between deployed files and repo
   templates, file modes. What must not appear is a changed line assigning
   a secret. If one does, that value was recovered wrongly; fix it before
   converging for real.

   A second, independent check: the recovered GitHub deploy key's public
   fingerprint must match the deploy key registered on this repository.

   ```bash
   python3 -c 'import base64,sys;sys.stdout.buffer.write(base64.b64decode(input()))' \
       <<< "$VAULT_GITHUB_DEPLOY_KEY_B64" > /tmp/k && chmod 600 /tmp/k
   ssh-keygen -y -f /tmp/k | ssh-keygen -lf - ; shred -u /tmp/k
   gh repo deploy-key list -R metabolomics-us/fiehnlab-slurm-cluster
   ```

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
