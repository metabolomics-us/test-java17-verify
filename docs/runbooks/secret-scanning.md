# Secret scanning (betterleaks, not GitGuardian)

The PR-time secret gate is **betterleaks**, run by the Woodpecker plugin
`codeberg.org/woodpecker-plugins/betterleaks`. It replaces the GitGuardian
(`ggshield`) scan; `.gitguardian.yaml` is still in the repo and the GitGuardian
dashboard may still be watching the org, so until that is turned off the two
scanners are independent and can disagree. See "Leaving GitGuardian" below.

Two files matter:

| Path | What it is |
| --- | --- |
| `.woodpecker/secrets.yml` | the workflow: docker agent, full-history clone, pinned scanner |
| `.betterleaksignore` | accepted findings, one SHA-256 fingerprint per line |

`.woodpecker/gates.yml` is the other workflow on this repo (toolchain gate, hive
exec agent). Both run on every PR and on pushes to `main`, in parallel, and post
their own commit status (`ci/woodpecker/pr/gates`, `ci/woodpecker/pr/secrets`).

## What the scan covers

* **Mode `git`**: committed additions on history reachable from `HEAD` and the
  available refs, including merge patches. A secret that a later commit deleted
  is still found. Uncommitted changes are *not* scanned.
* Built-in detection rules, recursive decoding to 5 levels, archives to 8 levels.
* **No credential validation and no revocation** -- the plugin never asks a
  provider whether a finding is live. Treat every new finding as live until
  proven otherwise.
* Not scanned: files betterleaks excludes by its own built-in rules, content
  past its size/diff/archive limits, and symlinked paths. Skipped inputs are
  logged as warnings -- read them, a silently skipped file is a scan gap.

The scan is fail-closed in three places: an unknown finding fails the step, a
missing `.betterleaksignore` fails the step (`ignore_file` must exist), and a
shallow/partial clone the plugin cannot read fails the step. There is no
configuration that turns "could not scan" into green.

## Running it locally

Container (needs a working docker daemon; the image is ~static, no shell needed):

```sh
docker run --rm -v "$PWD:/workspace" \
  codeberg.org/woodpecker-plugins/betterleaks:0.1.0@sha256:887abf280c81b3fd2425a17edfd22b944f315ac19822ea07d725d8a36342a2b2
```

The CLI takes the same flags as the plugin settings (`--mode`, `--path`,
`--ignore-file`), so `betterleaks --path .` reproduces the gate. CI never relies
on a developer run; this is for reproducing a failure before pushing.

## When the gate fails

1. Read the finding line: `rule`, `path`, `line`, `commit`, `fingerprint`. The
   plugin **never prints the secret value** -- keep it that way when escalating.
2. Decide which case it is:

   * **Real credential** (or you cannot prove it is not one): rotate it first.
     Then, if it is in history, decide per "History with a real secret" below.
     Do **not** add its fingerprint to make CI green -- that hides the finding
     everywhere, in every path and commit, by design.
   * **Not a credential** (placeholder, template token, checksum, test fixture):
     verify it as a value, then add the fingerprint. See the recipe.

### Recipe: prove a fingerprint is a placeholder, without printing the secret

A fingerprint is `sha256` of the exact secret value, so you can test a
hypothesis about a value instead of reading it. Against the commit reported by
the finding, search the line for the span whose hash matches:

```sh
python3 - <commit> <path> <line> <fingerprint> <<'PY'
import re, sys, hashlib, subprocess
commit, path, line, fp = sys.argv[1:5]
src = subprocess.run(['git', 'show', f'{commit}:{path}'],
                     capture_output=True, text=True, check=True).stdout.splitlines()
text = src[int(line) - 1]
for i in range(len(text)):
    for j in range(i + 1, len(text) + 1):
        if hashlib.sha256(text[i:j].encode()).hexdigest() == fp:
            value = text[i:j]
            shape = ''.join('9' if c.isdigit() else 'a' if c.islower()
                            else 'A' if c.isupper() else '.' for c in value)
            # what sits to the LEFT of the value, letters masked out
            print('len', len(value), 'shape', shape)
            print('context:', re.sub(r'[A-Za-z0-9]', 'X', text[:i][-40:]))
            sys.exit(0)
sys.exit('fingerprint not on that line -- check the blob, not the worktree')
PY
```

A match whose shape is e.g. `AAAAAA-AA` (`CHANGE-ME`) or `..AAAAAAAAAA.AA.AAAA..`
(a `@@TEMPLATE@@` token) is a verified non-credential. A match that looks like
high-entropy mixed case, or no match at all, is **not** a verdict -- escalate.

Then add the fingerprint to `.betterleaksignore` under a `#` comment naming the
class and at least one site. `#` comments and blank lines are allowed in that
file; an invalid fingerprint line fails the step.

## History with a real secret

Order matters: **rotate, then decide about history.** A rewritten history
requires every clone and fork to be discarded, and any token that was ever
pushed must be treated as compromised even after the file is deleted --
`mode: git` exists precisely because deletion proves nothing.

1. Rotate/revoke the credential at the issuer.
2. Commit the removal (or move it into the ansible vault, `group_vars/all/vault.yml`).
3. Re-run the scan. The fingerprint stays in the history scan, so it must go into
   `.betterleaksignore` with a comment saying *rotated <date>*, or history gets
   rewritten. Rewrite only for something that must not stay readable at all
   (a live key, PII, third-party IP); coordinate first, because every clone of
   this repo and every open branch becomes invalid.
4. Update the cluster tree provenance record if a node's credential changed.

## Baseline of 2026-11-17 (what is in `.betterleaksignore`)

First full-history run: `codeberg.org/.../betterleaks:0.1.0`, `mode: git`,
612 commits of history available to the scanner, step runtime 5 s.

* **30 findings**, collapsing to **11 distinct fingerprints** over 6 files -- the
  same placeholder re-committed many times, not 30 separate leaks.
* All 11 were located by hash on the reported blob and classified: 4
  `CHANGE-ME`-style placeholders in `*.example` / plan docs, 1 `@@…@@`
  substitution token in the autoinstall user-data templates, 2 literal
  placeholder words inside documented `postgres://` DSN examples, 1 Ansible
  `update_password: on_create` keyword, 1 public release-artifact sha256 pin, and
  2 synthetic IPMI fixtures that `scripts/test-bmc-role.sh` writes to a throwaway
  temp file. **No live credential.**
* The two IPMI fixtures are the only ones whose value is not self-evidently a
  placeholder. They are accepted because the file is a test script that writes
  them to `$tmp/cred`, and because `.gitguardian.yaml` already records this
  repo's standing policy that a path containing "test" holds test credentials.
  That is a judgement, not a proof: if either value ever matches a real BMC
  account, rotate it and drop the line.

Reproduce the counts with the local run above, or read them off the `secrets`
workflow log on any PR.

## Known gaps

* Uncommitted and unstaged work is not scanned; only `push`/PR events are.
* Only the two branches/events in `when:` run. A push to a long-lived branch
  other than `main` gets a PR scan only if a PR exists.
* `.betterleaksignore` and the plugin `settings:` come from the scanned
  repository, so a PR can widen its own baseline. Review every diff to those two
  files as a security change.
* No credential validation, no revocation, no alerting outside CI, and no
  org-wide sweep of repos other than this one.
* `WOODPECKER_DEFAULT_WORKFLOW_LABELS=cluster=hive` does **not** apply to this
  workflow, because it declares its own labels. If someone deletes that `labels:`
  block the workflow would ask for `cluster=hive`, no docker agent advertises
  it, and the scan would simply never run -- green-by-absence. Keep the block.

## Leaving GitGuardian

`.gitguardian.yaml` (v2 config, path exclusions mirrored from the dashboard) is
kept for the moment. Before deleting it, confirm what the dashboard actually
covers -- org-wide push protection versus per-repo PR scans -- because push
protection is a control this repo does not reproduce: betterleaks runs as a CI
step after the push, so a secret does reach GitHub before being flagged. If the
dashboard provides pre-receive blocking, that capability is lost when it is
disabled and has no equivalent here.
