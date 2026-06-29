# Design: Sync Tutorial Docs with Current Scripts (2026-06-29)

## Problem

Four recent merged PRs left the tutorial docs out of sync with the actual scripts and config:

| PR / Commit | Change | Doc gap |
|-------------|--------|---------|
| f6a84b5 | `cluster_users` moved from `main.yml` → `users.yml` | `01-prerequisites.md` table still says `main.yml` |
| 5b587d7 | `pubkey` scalar → `pubkeys` list | `01-prerequisites.md` table still says `pubkey` |
| PR #73 (7958f51) | `scripts/ipmi-power.sh` added | Not referenced anywhere in the tutorial |
| PR #78 (0280ee6) | Slurm MaxTime raised to 30 days | `06-validate.md` sinfo example shows `infinite` instead of `30-00:00:00` |

## Scope

Four tutorial markdown files + one HTML regeneration. No script changes.

## Changes

### 1. `docs/runbooks/tutorial/01-prerequisites.md`

Fix the `cluster_users` row in the "Configure group_vars" table (section 3):

- **File**: `main.yml` → `users.yml` (`ansible/group_vars/all/users.yml`)
- **Field**: `{name, uid, comment, pubkey}` → `{name, uid, comment, pubkeys: [<key>]}`

The description below the table ("The `cluster_users` list drives account creation…") stays unchanged — it's still accurate.

### 2. `docs/runbooks/tutorial/06-validate.md`

Update the example `sinfo` output in section 1 to show `30-00:00:00` instead of `infinite` in the TIMELIMIT column. This matches what `sinfo` actually prints now that MaxTime is `30-00:00:00` on all partitions.

### 3. `docs/runbooks/tutorial/07-lifecycle.md`

Add a **"Power control (day-2)"** section between the existing "Remove a compute node" and "Add a storage node" sections. Content:

- Introduce `scripts/ipmi-power.sh` as the day-2 general-purpose IPMI tool: `on/off/reset/cycle/status`, any subset of nodes, runs from the workstation.
- Show the usage pattern: `IPMI_USER=diego ./scripts/ipmi-power.sh <cmd> [node ...]`
- Show concrete examples: status all nodes, reset one node, power off a subset.
- Distinguish from `bootstrap/power-compute.sh`: that script is provisioning-specific (sets one-time PXE + polls `sinfo` for `idle`); `ipmi-power.sh` is for day-2 power management.

### 4. `docs/runbooks/tutorial/08-repair.md`

In the "Failure-mode quick reference" table, update the "Node won't PXE-boot" row:

- Replace the raw `ipmitool` one-liner for power cycle with `scripts/ipmi-power.sh reset N`.
- Keep the raw `ipmitool` command as a fallback (for when the scripts directory isn't on PATH or you're working from a machine without the repo).

### 5. `docs/install-guide.html`

Regenerate from the updated markdown:

```bash
python3 scripts/build-install-guide.py
```

## Out of scope

- CVMFS URL fix (PR #76/#77) — transparent to users, no user-facing commands changed.
- Warewulf site overlay resolv.conf (PR #77) — internal infrastructure fix, no tutorial steps affected.
- `operations.md` / `drills.md` / `monitoring.md` — not touched by any of these PRs.

## Acceptance criteria

- `01-prerequisites.md` table shows `pubkeys: [<key>]` and `users.yml`.
- `06-validate.md` sinfo example shows `30-00:00:00` for all three partitions.
- `07-lifecycle.md` has a "Power control" section documenting `scripts/ipmi-power.sh`.
- `08-repair.md` failure table references `ipmi-power.sh reset N` for power cycle.
- `docs/install-guide.html` rebuilt and committed.
