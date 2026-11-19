# Secret scanning (betterleaks, not GitGuardian)

The PR-time secret gate is **betterleaks**, run by the Woodpecker plugin
`codeberg.org/woodpecker-plugins/betterleaks`. It replaces the GitGuardian
(`ggshield`) scan. `.gitguardian.yaml` is still in the repo but nothing here runs
it: no GitGuardian status or check run has ever appeared on this repo, `ggshield`
is not installed, and there are no git hooks. It is inert config, not a control,
and betterleaks is therefore the only enforced secret gate -- see "Leaving
GitGuardian" for what was measured and what still needs org-level confirmation.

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

The CLI takes the same flags as the plugin settings (`mode`, `path`,
`ignore_file`), so `betterleaks git . --ignore-file .betterleaksignore` reproduces
the gate. Two things to know when reproducing:

* the baseline loads **automatically** from the scan target even without the flag,
  so a local run is never baseline-free unless you remove the file (or scan a
  tree that lacks it) -- measured in "Proof the gate is live" below;
* the authoritative scanner is the pinned image. A locally installed binary is a
  smoke check only: plugin 0.1.0 embeds betterleaks v2.0.0-rc.5, and rc.5 and rc.7
  happen to agree on this repo (findings=18 each, identical fingerprints), but the
  gate is whatever that digest runs.

CI never relies on a developer run; this is for reproducing a failure before
pushing, and for the controls.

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
high-entropy mixed case, or no match at all, is **not** a verdict -- escalate. To
go the other way (suspected value -> fingerprint) without retyping anything into
CI, `echo -n '<value>' | betterleaks fingerprint` prints it directly; with no
HMAC key configured it equals `sha256(value)`.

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

* **Allow markers are honored**: `betterleaks:allow` or `gitleaks:allow` on a
  finding line suppresses it, measured above, and plugin 0.1.0 exposes no setting
  to turn that off (its whole surface is `mode`, `path`, `revision`,
  `ignore_file`, `ignore`). So a PR can silence its own finding with a comment.
  This is not a new class of hole -- a PR can equally append its own fingerprint
  to `.betterleaksignore`, which the plugin's own docs call out -- but it means
  the reviewer, not the tool, is the last line: read any diff that adds either
  marker or a baseline line. A grep-based CI check for added markers is the
  obvious fix and is deliberately not in this PR: prose such as this runbook
  names the markers, so it needs a design decision (file-type scoping or an
  escape hatch) before it stops being a false-positive machine.
* **Rules can change under the pin, though not measurably so yet.** Plugin 0.1.0
  embeds betterleaks v2.0.0-rc.5 (`go.mod` at that tag). Measured on `main`
  without a baseline, rc.5 and the current rc.7 binary agree exactly: findings=18
  each, 11 distinct fingerprints, sets identical and equal to the baseline. So no
  drift is demonstrated here; the digest pin rests on the simpler fact that
  `latest` is already a different image than `0.1.0` (`7c7fc11c…` vs
  `887abf28…`), which is enough to make a mutable tag unacceptable for a gate.
  Record the scanner version when a baseline changes, because rules *may* move in
  a release nobody tested against this repo.
* **An earlier draft of this runbook claimed rc.7 reported zero findings where
  rc.5 reported 18.** That was wrong, and the wrongness is instructive: the zero
  came from scanning a tree that already contained `.betterleaksignore`, i.e. the
  auto-loaded baseline above, not from a version difference. Any local scan in
  this checkout that reports zero deserves the same suspicion as a green CI run.
* **Compare fingerprints, not counts.** CI reported 30 findings where a local
  `main`-only scan reports 18: the counts depend on which refs the clone has, and
  the plugin "never fetches other refs". The *distinct fingerprint set* is what
  matched exactly, so that is what a baseline review should diff.
* Validation exists in the scanner (`--validate`, `--analyze`, per-rule provider
  probes) but plugin 0.1.0 has no setting for it, so CI does not validate or
  revoke. It is server-side env (`BETTERLEAKS_VALIDATE`), not repo-controlled.
* Uncommitted and unstaged work is not scanned; only `push`/PR events are.
* Only the two branches/events in `when:` run. A push to a long-lived branch
  other than `main` gets a PR scan only if a PR exists.
* `.betterleaksignore` and the plugin `settings:` come from the scanned
  repository, so a PR can widen its own baseline. Review every diff to those two
  files as a security change.
* No alerting outside CI, and no org-wide sweep of repos other than this one.
* The gate is **pre-merge**, not pre-push: `ci/woodpecker/pr/secrets` is a
  required check, so a detected secret blocks the merge (see "What makes the gate
  block"). The residual ways a secret still reaches `main` are the two human ones
  -- an admin merge with `--admin`, and a PR that adds its own
  `.betterleaksignore` line -- plus anything already in history.
* **Admin bypass is allowed, by decision** (operator call, 2026-11-17 evening).
  Both rulesets on `main` carry `bypass_actors: [OrganizationAdmin,
  RepositoryRole]` with `bypass_mode: pull_request`, so `gh pr merge --admin`
  can land a PR over a red `ci/woodpecker/pr/secrets`. That was the state before
  this gate existed; it was stripped for a few hours and then restored, because
  a gate nothing can pass while Woodpecker is down converts a CI incident into a
  total release freeze, and the alternative escape hatch -- editing the ruleset
  mid-incident -- is a worse control than an attributable override.
  `bypass_mode: pull_request` scopes it to PR merges only: direct pushes to
  `main` are still refused (`pull_request`, `non_fast_forward`, `deletion`), so
  the bypass never becomes a push path.
  The enforced statement is therefore: **an ordinary merge cannot land with a red
  scan; an admin merge can, and it leaves a trace.** Since that path is not
  prevented, it has to be detected -- which it can be, from the API alone:

  ```sh
  R=metabolomics-us/fiehnlab-slurm-cluster
  gh api "repos/$R/pulls?state=closed&per_page=100" --jq \
    '.[] | select(.merged_at != null) | "\(.number) head=\(.head.sha[0:7]) merged_by=\(.merged_by.login // "?")"'
  # for each head sha, ask whether the scan was red or never reported when it merged
  gh api "repos/$R/commits/<head-sha>/status" --jq \
    '[.statuses[] | select(.context | startswith("ci/woodpecker")) | "\(.context)=\(.state)"]'
  ```

  A merged PR whose `ci/woodpecker/pr/secrets` on the **head** commit reads
  `failure` (or `pending` -- a required check that never reported also blocks an
  ordinary merge, so passing on it was also an override) went in over the gate.
  Re-scan that commit before deciding it was benign.

  That recipe is scripted, because a control that depends on someone remembering to
  hand-page through 250 merged PRs does not get run:

  ```sh
  ops/ci/gate-override-audit.py --since 2026-11-10 \
    --acked ops/ci/gate-overrides-acked.tsv      # exit 1 = an unreviewed override
  ```

  It reports three distinct things, and keeping them distinct is the whole design:
  **override** (the control was in force and was not green), **no-CI** (nothing
  Woodpecker-shaped ran on that head at all, a coverage gap rather than a walk-past)
  and **uncontrolled** (the merge predates the control, so there was nothing to
  override). Reading the last two as overrides is not a theoretical worry: the first
  version of this audit reported 86 overrides across 52 PRs, all of them invented, by
  assuming today's check names had always existed. `ci/woodpecker/pr/secrets` began
  2026-11-17T21:31:32Z and `ci/woodpecker/pr/gates` the same moment; before the split
  the merge gate was `ci/woodpecker/pr/woodpecker`, because the context name comes
  from the workflow file path. `ops/ci/required-contexts.tsv` declares when each
  control came into force, and the format is a full timestamp for a reason -- a
  bare date there made every merge in the 21 hours before the scan's first run look
  like an override.

  What it currently finds over all history (`--since 2026-09-01`, 120 merged PRs):
  three merges that landed with the gate reporting `failure` on the head commit --
  #187, #200, #197, all `ci/woodpecker/pr/woodpecker=failure`, all before the bypass
  actors existed, so they went in with the ruleset of the day reporting red -- one
  no-CI gap (#196), 76 clean, and 40 uncontrolled merges from before the ruleset was
  created 2026-09-23T18:58:45Z. `ops/ci/gate-overrides-acked.tsv` is deliberately
  empty: those three have not been reviewed and accepted by anyone, and acknowledging
  is a human act with a reason in the notes column.
  `required_approving_review_count` is `0`, so no review is demanded in its
  place, and the `copilot_code_review` rule is `review_on_push: true` (requests a
  review, does not require a pass) with zero check runs on this repo, so it is
  inert and cannot strand a PR.
  The cost of the chosen posture is the other direction: a red scan *is*
  mergeable by an admin, so the control leans on the detection recipe above
  actually being run. To tighten it for a window -- an incident, a migration --
  drop the actors, and put them back afterwards. Both directions are a
  full-object `PUT` (there is no PATCH for rulesets, see the note below):

  ```sh
  gh api repos/metabolomics-us/fiehnlab-slurm-cluster/rulesets/23895854 > /tmp/rs.json
  python3 - <<'PY'
  import json
  d = json.load(open('/tmp/rs.json'))
  # tighten for the window:
  d['bypass_actors'] = []
  # ...and restore the posture this repo normally runs with:
  # d['bypass_actors'] = [
  #   {"actor_type": "OrganizationAdmin", "bypass_mode": "pull_request"},
  #   {"actor_type": "RepositoryRole", "actor_id": 5, "bypass_mode": "pull_request"}]
  json.dump({k: d[k] for k in ("name","target","enforcement","conditions","rules","bypass_actors")
             if k in d}, open('/tmp/rs-put.json','w'))
  PY
  gh api -X PUT repos/metabolomics-us/fiehnlab-slurm-cluster/rulesets/23895854 \
    --input /tmp/rs-put.json
  ```

  Ruleset 24010281 (`protect main`) takes the same edit if the same posture is
  wanted there. Verify afterwards with
  `gh api repos/.../rulesets/<id> --jq '{bypass: .bypass_actors, can: .current_user_can_bypass}'`
  and re-read `.rules` to confirm the required contexts and `strict` survived the
  round-trip -- a `PUT` writes the whole object, so a truncated body silently
  removes rules.

**That refusal was tested, not assumed.** PR #265 was branched off the commit
*before* the last merge to `main`, with a comment in a file `main` had not
touched, so it conflicted with nothing and violated exactly one rule:
`strict_required_status_checks_policy` (`mergeable_state=behind`). Same PR, same
command, both directions:

| `bypass_actors` on 23895854 | `gh pr merge 265 --merge --admin` | outcome |
| --- | --- | --- |
| `[]` | refused: `2 of 2 required status checks are expected` | `state=open merged=false` |
| `[OrganizationAdmin]`, added temporarily | accepted | `state=closed merged=true` |

Bypass was restored to `[OrganizationAdmin, RepositoryRole]` afterwards, on the
operator's decision above: both rulesets re-read `can_bypass:
pull_requests_only`, with required contexts `ci/woodpecker/pr/gates` +
`ci/woodpecker/pr/secrets` and `strict_required_status_checks_policy: true`
confirmed intact after the round-trip. The A/B stands as the measurement of what
those actors actually do.

Two things that test exposed, both worth remembering:

* `GET /repos/{o}/{r}/pulls/{n}/merge` returns **404 in both states**, bypass on
  and bypass off. It reports mergeability, not who may override policy, so it is
  not a way to check whether admin bypass is live. The only signal that worked
  was attempting the merge.
* The ruleset's fields are `required_status_checks` (a list of `{context}`) and
  `strict_required_status_checks_policy`. There is no `.checks` and no `.strict`:
  a `jq` probe for those yields `0` and `null`, which looks exactly like "no
  checks required, not strict" on a ruleset that requires two checks and is
  strict. Dump `.rules` rather than guessing field names.

The probe's one-line comment did reach `main` during the bypass-on half of that
A/B (that is what made the merge succeed), and the PR removing it (#266) merged
normally, without `--admin`, which is the proof that ordinary merges were
unaffected by the whole exercise.
* `WOODPECKER_DEFAULT_WORKFLOW_LABELS=cluster=hive` does **not** apply to this
  workflow, because it declares its own labels. If someone deletes that `labels:`
  block the workflow would ask for `cluster=hive`, no docker agent advertises
  it, and the scan would simply never run -- green-by-absence. Keep the block.

## What makes the gate block (branch protection, 2026-11-17)

`main` is governed by **repository rulesets**, not by classic branch protection.
A `404 Branch not protected` from `/branches/main/protection` therefore does not
mean unprotected -- ask the right endpoint:

```sh
gh api repos/metabolomics-us/fiehnlab-slurm-cluster/rulesets \
  --jq '.[] | "\(.id) \(.name) \(.enforcement)"'
```

| Ruleset | Rules on `refs/heads/main` |
| --- | --- |
| `Woodpecker CI required` (23895854) | `required_status_checks`, strict=true |
| `protect main` (24010281) | `pull_request`, `non_fast_forward`, `deletion`, `copilot_code_review` |

Since 2026-11-17 the required contexts are `ci/woodpecker/pr/gates` and
`ci/woodpecker/pr/secrets`, which is what this layout reports. Before that the
ruleset named `ci/woodpecker/pr/woodpecker`, the context the old root
`.woodpecker.yml` produced.

**The trap, measured on PR #262.** A required context is derived from the
workflow *filename*, so moving `.woodpecker.yml` to `.woodpecker/gates.yml`
renames it. With the ruleset still naming the old context, PR #262 sat at
`mergeable_state=blocked` **while its head commit reported both new contexts as
`success`** -- a required check that nothing can report does not fail, it locks,
and it presents as `blocked` / "Expected: waiting for status", never as red. The
same commit went to `mergeable_state=clean` as soon as the ruleset pointed at the
two real contexts, with no other change. So:

* any rename or move of a file in `.woodpecker/` must come with the same edit to
  ruleset 23895854, in the same change;
* There is **no PATCH for rulesets**: `PATCH .../rulesets/23895854` 404s with
  `documentation_url: .../rest` (a route-level 404, not a permissions error)
  while `PUT` on the same id returns 200. Measured on 2026-11-17, and note that
  `gh` does not expand `{placeholder}` in a path -- an unsubstituted `{id}` also
  404s, which is easy to misread as a token or verb problem. Send the full object
  (`name`, `target`, `enforcement`, `conditions`, `rules`, `bypass_actors`) built
  from a `GET` of the current ruleset, changing only what you mean to change;
* if the gate itself must be removed to unblock a merge, delete nothing: point
  `required_status_checks` at the contexts that actually exist.

Practically: a ruleset that names a stale context is invisible breakage on every
future PR, and it is a *merge* outage rather than a *CI* outage, so it looks
nothing like a broken pipeline.

Two draft PRs (#245, #156) branched off the old layout still report only
`ci/woodpecker/pr/woodpecker`, so they cannot satisfy the new required contexts
until they are synced with `main` and re-run (`gh pr checkout`, `git merge main`,
`git push`, or re-run the pipeline).

To make the gate non-bypassable by admins, drop the bypass actors from both
rulesets -- that was done on 2026-11-17 14:05, measured (the A/B above), and
reverted the same evening: with `current_user_can_bypass: never`, a Woodpecker
outage stops *every* merge to `main`, including a fix for the outage itself.
Reverting is a full-object `PUT` per the note above; the required contexts
(`ci/woodpecker/pr/gates`, `ci/woodpecker/pr/secrets`) and
`strict_required_status_checks_policy: true` are unchanged either way, so only
the override path moves. Adding classic branch protection with
`enforce_admins: true` is the other lever, but do not run both mechanisms at
once: two sources of truth on one branch is how the stale-context lock in the
section above happened.

### Verified on `main` itself (push leg, 2026-11-17)

The PR leg proved out on other people's branches before it proved out on `main`,
which is the one that matters: pipeline **195** (`event=push`, `ref=refs/heads/main`, the
merge commit of #262) finished `success` with **both** workflows present --
`gates` on agent 11880 and `secrets` on agent **11559**, the docker backend. So
the trigger pair (`event: pull_request, manual` / `event: push, branch: main`),
the digest-pinned images, and the auto-loaded baseline all work on `main`, not
only on a PR ref.

Two branches that predated the file move were synced to `main` the same day
(#245, #156). #156 went green on both contexts after its `ansible/site.yml`
conflict was resolved by keeping both sides of an additive conflict (main's
`docker` and the branch's `chemlake_mcp`, both before `nginx`). #245 reports both
contexts and `secrets` passes, but its `gates` fails -- and that failure is
**pre-existing, not from the sync**: its pre-sync pipeline 147 was already red,
and `main` was green at the same moment. Do not read #245's red as the gate
malfunctioning.

### Headless log retrieval does not work

Pipeline and workflow metadata come back as JSON, but **step logs do not**: every
log route variant tried (`/api/repos/34/pipelines/196/logs/...`, slug and numeric
repo, `?access_token=` and `Authorization: Bearer`) returns the SPA's
`index.html` with HTTP 200, i.e. the reverse proxy falls through to the frontend
instead of the API. `woodpecker-cli` is not installed here, and `ssh
ci.metabolomics.us` fails host-key verification (do not auto-accept it; verify
the fingerprint out of band). So when a gate fails, this repo currently gives you
the *status* of every step headlessly and the *reason* only in a browser. Wiring
up a working log path (known-host entry plus a documented CLI call, or a log
endpoint that does not fall through) is open work.

## Proof the gate is live (controls, 2026-11-17)

"no potential secrets found" is also what an empty or vacuous scan prints, so the
gate was tested in both directions. Controls ran the standalone scanner at
**v2.0.0-rc.5** -- the version plugin 0.1.0 embeds (`go.mod` at that tag) -- on
throwaway clones, never on a branch anyone has to merge. Values were never
printed (`--redact`).

| Control | Setup | Result |
| --- | --- | --- |
| CI, gate as merged | pipeline 190, `mode: git`, baseline present | `no potential secrets found`, step exit 0 |
| Baseline attribution | clone of `main`, ignore file **removed** | 18 findings, **11 distinct fingerprints -- set-equal to `.betterleaksignore`** |
| Liveness | same clone + one committed synthetic 40-char key | 19 findings, 12 distinct (11 + the new one) |
| Baseline is not a blanket mute | same canary clone, baseline present | exactly **1** finding: the canary. Unknown values still fail |
| Auto-load | one tree, identical refs | no file: 18 -> file present, *no flag*: **0** -> file removed: 18 |
| Marker bypass | single file, canary line | no marker: 1 -> `# betterleaks:allow`: **0** -> unrelated comment: 1 |

Two consequences worth internalising:

* the ignore file **loads automatically** from the scan target, so any local
  `betterleaks` run inside this checkout silently applies the baseline. The
  workflow still passes `ignore_file` explicitly, because that path *fails* when
  the file is missing while auto-load would simply scan with no baseline;
* the fingerprint is plain `sha256(value)` **while no HMAC key is configured**
  (verified: the canary's fingerprint equals the SHA-256 of the value written).
  If anyone sets `BETTERLEAKS_FINGERPRINT_HMAC_KEY` or `--hmac-key`, every line
  in `.betterleaksignore` stops matching and the gate goes red -- the safe
  direction, but expect it and re-derive the file rather than deleting it.

## Leaving GitGuardian (what is and is not true, 2026-11-17)

I earlier justified keeping `.gitguardian.yaml` on the grounds that it preserved
GitGuardian *push protection*, which CI cannot reproduce. That justification was
inferred, not checked, and it does not survive checking. Measured here:

* no GitGuardian status context or check run on **any** of the last 100 commits.
  The only contexts that have ever appeared are `ci/woodpecker/*` (45
  `pr/woodpecker`, 27 `push/woodpecker`, plus the new `gates`/`secrets`).
* `ggshield` is not installed on this machine, and the repo has no git hooks
  (`core.hooksPath` unset, only `.sample` files in the common dir), so nothing
  here runs it locally either.
* The org has no repository matching `forward|auth|oauth`, and nothing in
  `.woodpecker/` references GitGuardian.

So there is **no evidence of any GitGuardian control on this repo, server-side or
local**. `.gitguardian.yaml` is inert configuration: a v2 exclusion list whose
comment claims the paths are "mirrored from the GitGuardian dashboard", a
dashboard nobody here has confirmed exists. Its `**/*[Tt][Ee][Ss][Tt]*` glob is
also strictly weaker than the betterleaks baseline, which fingerprints individual
verified non-credentials instead of excluding every path containing "test".

The file is kept anyway, deliberately, because deleting it cannot strengthen
anything and might break a teammate's local `ggshield` run -- but it must not be
read as a control, and a header saying so now sits at the top of it. **The only
enforced secret control on this repo is the betterleaks required check**, which
runs after the push lands on GitHub and blocks the merge, never the push.

Before anyone re-enables GitGuardian (or trusts it), confirm in the org's Settings
→ GitHub Apps and the GitGuardian dashboard whether it is installed at all. That
check needs org-level access this session does not have.

## The three overrides on record

`ops/ci/gate-overrides-acked.tsv` carries three acknowledged merges. They are the only
overrides in the repo's history — the audit finds 3 in 121 merged PRs — and each was
reviewed on 2026-11-18 on operator instruction, by the agent, not by a human signature.
The distinction is recorded in the file's own header, because an ack that reads like a
human sign-off is a worse record than no ack.

**What the red gate was.** All three are `ci/woodpecker/pr/woodpecker`, the single
`.woodpecker.yml` pipeline that ran `ops/ci/woodpecker-gates.sh`: tests and lint. The
betterleaks workflow did not exist until `2026-11-17T21:31:32Z` (see
`ops/ci/required-contexts.tsv`), so **none of these three bypassed a secret scan**. That
is the single most important fact in this section, and it is what the ack accepts: quality
risk that was never re-tested, not credential exposure.

**What was re-checked.** Every added line of each landed diff (`git diff <merge>^1
<merge> -U0`), scanned with betterleaks 1.10.1 (466 rules) and an explicit
crypt/ssh/token pattern sweep:

| PR | added lines | betterleaks | class of what it changed |
|---|---|---|---|
| #187 | 854 | 0 findings | MikroTik SNMP monitoring (role files, dashboards) |
| #200 | 2893 | 3 findings, all placeholders | gpu/desktop autoinstall, rescue-os, head auth |
| #197 | 286 | 0 findings | the Woodpecker-on-fry migration itself |

The three #200 findings are `vault_viking_database_url: "CHANGE-ME"` (the
`generic-credential-uri` hit is the example DSN in the trailing comment), and
`password: "@@WOHLGEMUTH_PW_HASH@@"` at two sites — a substitution token, not a value.

**The one item that mattered, and why it is not attributed to these merges.** #200's diff
carries a committed `$6$` hash for the wheel `admin`. Pickaxe says the salt entered the
tree in `94ed2b2` (2026-06-09, "add local admin user 'diego' to head kickstart"), five
months *before* the override, and it left in `578c72c` (#272, 2026-11-18). `git grep
'\$6\$[A-Za-z0-9./]{8,}' origin/main` now returns one hit, inside
`scripts/test-kickstart-credentials.sh`, where it is a planted test fixture. So the
credential class survives nowhere on `main` — but it sat there for five months, which is
the point of the next section.

**Limitation, stated rather than buried.** No ack can say *why* its pipeline failed.
`ci.metabolomics.us/api/repos/<id>/pipelines/<n>` returns **401** without a token, and the
`/logs` path returns the SPA HTML shell with **200** regardless of authorisation — so a
status code there proves nothing about log readability, and it took reading the body to
find that out. #187's pipeline (`repos/22/pipeline/43`) predates the repo migration and
returns 404: that log is gone, not merely private. The acks therefore rest on "no
credential landed", which is checkable, and explicitly not on "the failure was benign".

### The scanner does not detect the class that actually sat here for five months

That is worth stating plainly, because it is counter-intuitive — and it is **not a new
finding**. `scripts/test-kickstart-credentials.sh` already records it in its own header:
"ci/woodpecker/pr/secrets passed that file, and correctly so: betterleaks looks for
credential-shaped tokens and entropy, and a bare `$6$…` hash is neither"
(metabolomics-us/fiehnlab-slurm-cluster#269 ask 4). What follows is an independent
re-measurement of that claim, done while reviewing the overrides, not its discovery. The
local betterleaks build ships 466 rules; a fixture containing a `$6$rounds=655360$…` SHA-512 crypt hash, a
`$y$j9T$…` yescrypt hash, a `$2b$12$…` bcrypt hash, a bare `AKIA…` key id, an `xoxb-`
token and a `BEGIN OPENSSH PRIVATE KEY` header produced **2 findings**: `github-pat` (the
`ghp_` value) and `generic-api-key`. None of the crypt(3) forms, and no rule id in the
resolved config matches `crypt|shadow|htpasswd|passwd|hash`. The rules are vendor-shaped:
they look for known provider token formats, not for a POSIX password hash in a kickstart.

Two consequences:

* **Do not read the table above as "the secrets gate would have caught it anyway."** It
  probably would not have. The kickstart hash is not evidence that a scan was missed; it
  is evidence that the scan has no rule for that shape.
* The `secrets` workflow runs the upstream plugin's embedded SDK, which may carry more
  rules than this build, so the claim is not proven against CI — only against the local
  engine. Until it is proven, the control must not depend on that engine for this class.

So the control no longer depends on that engine for this class.
`scripts/test-no-credential-literals.sh` — auto-discovered by `scripts/test-all.sh`, so it
runs in `ci/woodpecker/*/gates` with no new dependency — checks three structural shapes
over **every tracked file**: crypt(3) literals by hash id (`$1$ $2a$ $2b$ $2y$ $5$ $6$ $7$
$ar97$ $y$`, including the `rounds=N$` form), PEM/OpenSSH private-key blocks, and
`--iscrypted --password=<literal>` where the value is neither a Jinja expression nor an
`@@SUBSTITUTION@@` token. The allowlist is per *(path, pattern-id)* with a written reason,
and its only entry is the planted fixture inside `test-kickstart-credentials.sh`.

Measured on 2026-11-18: **539 tracked files, 0 findings, 1 allowlisted.** Its self-test
plants five classes and requires all five to be caught, requires a compliant
Jinja/`@@TOKEN@@`/`$1$2` file to pass, and requires an *empty* target to fail rather than
report clean. That self-test is what caught the first version of the crypt pattern matching
none of the real formats — every genuine crypt string is `$id$[rounds$]salt$hash`, so a
character class without `$` misses the `rounds=` and bcrypt-cost forms entirely. The same
self-test discipline exists because the first three scans run during this review each
reported "no leaks found" against a directory that had not been written to.

## Who tells ops (the scheduled override audit, 2026-11-19)

Detection that a gate was walked past is worthless if reading the report is a manual
errand. Three merges sat unexamined for weeks that way. So the auditor now runs on a
schedule and publishes to one tracking issue: `.woodpecker/audit.yml` →
`ops/ci/gate-override-audit-notify.py` → issue labelled `gate-override-audit`.

`ops/ci/gate-override-audit.py` is unchanged and still the classifier. The notifier
collects pulls and per-head commit statuses from the REST API into the auditor's
documented `--fixture-dir` shape, replays the real auditor as a subprocess, and
publishes. No `gh` dependency: the hive exec agent's container image is fixed by the
server and this repo has never enumerated its contents, so the notifier uses only
Python's standard library, and the workflow prints its toolchain every run so a missing
interpreter is a line in a log rather than a mystery.

Measured on `main` at `a618cbe` (live API, `--dry-run` then two real runs):

```
collected=93 prs_audited=93 api_failures=0 overrides=0 no_ci=1 acknowledged=3
audit no-ci-gaps: created #277
audit no-ci-gaps: updated #277          # second run: no second issue, no comment
```

**When the audit is the thing that failed.** A `no_ci` finding exits 0 on purpose: one head
with no CI status means nothing was in a position to block, not that a gate was walked past.
But a dead webhook leaves every head sitting at `Expected`, and the standing operator decision
of 2026-11-17 -- admin-merge past a stalled CI during an outage, so an outage cannot freeze the
fix for the outage -- converts that into a wall of no-CI findings on a run that exits **0**.
"Nothing we examined ever ran CI" is a statement about the audit's sight, so it is reported as
one: when **every** audited head has zero `ci/woodpecker/*` status and at least three heads were
audited, the verdict is `inconclusive`, `reason=all-N-audited-heads-had-zero-ci-status`, exit
code 2. Acknowledging every gap in the window does not change it, because an ack speaks for a
merge and cannot certify a pipeline. Two zero-CI heads stay `no-ci-gaps`, and a single head
where CI ran keeps the ordinary reading: the rule is all-of-N with N >= 3, never a bare count,
so it cannot drift with the size of the audit window.

**The freshness rule exists and is not yet enforcing (2026-11-19, #279).** `ops/ci/audit-staleness.py`
decides whether a recorded audit timestamp is older than grace (default 45 days for a `@daily`
schedule) and exits 1 if it is not fresh -- including when the timestamp is missing, empty,
unparseable, written without a UTC offset, or in the future relative to `now`. It is deliberately
**not wired into `gates`**, for two reasons: the source of the timestamp is still undecided (a
heartbeat file the cron commits to main, versus reading #277 over an API that is 404 without a
token on a private repo), and a freshness check that lands before the cron does reddens every PR
at once. Until then, staleness is still a human reading `Last run:` on #277, and that is the
known gap, not an oversight. Try it by hand:

```
python3 ops/ci/audit-staleness.py --last-run-iso 2026-09-01T00:00:00Z   # exit 1, "stale", and the command to run
python3 scripts/test-audit-staleness.sh                                 # 21 cases, all injected `now`
```

### What the issue is for

* The body is rewritten on **every** conclusive run, clean included, and carries a
  `Last run:` timestamp. That timestamp is the proof of life; the comment is not.
* A comment is posted only when the finding set changes, so a daily run cannot bury
  the signal. The body holds the current state, so nothing is lost by staying quiet.
* **Nothing here ever closes it.** A clean run updates the body and leaves the issue
  open. The first revision closed the tracker on a clean sweep, which was wrong in a way
  only visible from the other side: `Last run:` lives in that body, so closing it on the
  first quiet week removed the only record that the audit runs at all, and "clean for a
  month" became indistinguishable from "the cron died in its sleep" — the exact confusion
  #277 was created to prevent. Closing is a human act; `find_tracking_issue()` reads open
  issues only, so a closed tracker is respected, and a later finding opens a fresh one
  rather than reopening a settled conversation.
* `#187`, `#197`, `#200` appear under *Acknowledged* and stay listed: acknowledging is
  recording, not deleting.

### Two things the first draft got wrong, and the fixes are tests now

* **The window skipped the history it existed to report.** With `--since 2026-11-10` —
  the date today's `ci/woodpecker/pr/gates` context began — the run reported a clean
  39 PRs, zero acknowledged, and never saw #187/#197/#200, which merged 2026-09-24
  through 2026-10-10. `--since auto` now reads the start from `ops/ci/required-contexts.tsv`,
  the date the earliest control came into force (2026-09-23): 93 PRs, 3 acknowledged.
  A test asserts the derived window starts on or before #187's merge.
* **`statuses queried 0` on a run that had just read 93 of them.** The auditor counts
  only its own queries; in replay mode the caller did the fetching. Reporting the
  auditor's zero would read as "nothing was looked at". The notifier now reports what
  it fetched.
* Related: `--max` is a page cap, and reaching it silently would drop the oldest part
  of the window. `collect()` now stops with an error instead of auditing less than it
  claimed.

### Provenance is stated in the body, not implied

Every body says who triggered the run (`--triggered-by`, which CI passes as
`$CI_PIPELINE_SOURCE`) and that **no human reviewed the output**. The notifier never
writes `ops/ci/gate-overrides-acked.tsv`, and a test asserts no code path writes the
ack ledger: an agent that acks its own findings closes the one loop nobody is supposed
to close. The two first runs above were manual and say so in the issue.

### Not enabled, and nothing in this repo can enable it

The workflow is inert until an operator does both of these:

1. `woodpecker-cli secret add --repository metabolomics-us/fiehnlab-slurm-cluster
   --name gate_audit_token --value <fine-grained PAT>` — `contents: read` plus
   `issues: read/write` on this repo only. Not the admin PAT: this job runs on a timer
   with nobody watching, so it must not hold merge rights.
2. Create the cron entry (`@daily`) for the repo, which needs a Woodpecker admin token.

Until then the file parses and never runs. Do not read its presence as coverage.
Without a token the notifier exits 2 naming the secret, so a renamed secret is a red
pipeline and not a "clean" report.

### The limit of this design, stated

A scheduled job that stops running emits nothing, and nothing is byte-identical to
"clean". Woodpecker cannot report that Woodpecker did not fire. Until the follow-up
lands, "the cron stopped" is detectable only by opening the tracker and reading its
timestamp. The next change inverts the burden: commit a heartbeat and have `gates` fail
when the last recorded run goes older than the schedule plus grace, so every PR becomes
the watchdog and a silent scheduler cannot survive a merge. That needs one design
decision — where the heartbeat lives — because a per-PR commit to a fixed path on a
branch cannot be read off the base without writing to a shared ref, which
`--admin` merges already make contentious. Fleet alerting is still separately unresolved
in #239: no Alertmanager exists, so this issue is a destination for *this* report only,
not for `FleetJobFailedCritical` or cert expiry.

### Running it by hand

```bash
export GATE_AUDIT_TOKEN=<fine-grained PAT>      # contents:read, issues:rw, this repo
python3 ops/ci/gate-override-audit-notify.py --since auto --dry-run   # writes nothing
python3 ops/ci/gate-override-audit-notify.py --since auto --max 300   # publishes
bash scripts/test-gate-override-audit-notify.sh                      # the offline cases
```

`--dry-run` still fails closed on a missing token. A dry run that prints a clean report
after a typo in `--repo` means nothing: check the PR count in the summary line.
