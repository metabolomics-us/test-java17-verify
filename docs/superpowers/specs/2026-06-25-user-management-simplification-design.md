# User-management simplification — design

**Status:** approved (2026-06-25), pre-implementation
**Goal:** Reduce adding a cluster user from *edit group_vars → 2 Ansible runs → rebuild the
Warewulf image → reboot all 8 compute nodes (~10 min)* to **one command (~60 s, no reboot, no image
rebuild)** — while keeping users declarative in git.

## Problem

Today `cluster_users` (in `ansible/group_vars/all/main.yml`) drives account creation, but compute
nodes get users baked into the Warewulf image via `wwctl image syncuser` (in
`scripts/ww-build-image.sh`). Because the image is stateless and applied at PXE boot, a new user
only reaches running compute after an **image rebuild + reboot of every compute node**. That is the
friction to remove.

## Goals / non-goals

**Goals**
- Add (and remove) a user with a single command run on the head.
- New users reach already-running compute **live** (no reboot, no image rebuild).
- Keep `cluster_users` as the git-tracked source of truth (survives a from-scratch rebuild).

**Non-goals**
- No external directory (LDAP/FreeIPA/SSSD) — rejected as overkill for this cluster.
- No change to authentication (SSH keys + munge; passwords stay disabled on compute).
- No Slurm accounting enforcement (`AccountingStorageEnforce` stays unset; `sacctmgr` optional).

## Key facts this design relies on

- `/home` is a **BeeGFS bind** mounted on head + compute, so a user's home dir and
  `~/.ssh/authorized_keys` are created once (on the head) and visible everywhere automatically.
- `wwclient` runs as a daemon on compute and re-applies the **runtime** overlay every **60 s**
  (`warewulf.conf` `update interval: 60`). So a runtime-overlay change propagates live.
- glibc reads `/etc/passwd`/`/etc/group` per lookup, so replacing those files on a running node makes
  new users resolvable immediately without restarting anything.
- Storage nodes do not need name entries — BeeGFS ownership is by numeric UID. The live overlay
  targets compute; the head gets accounts from the new `users` role. Cluster-user account creation
  **moves out of the `common` role** into the `users` role (single owner), so storage no longer
  creates them (harmless either way, but no longer needed).

## Design

### Source of truth
`cluster_users` (unchanged shape): `{ name, uid, comment, pubkey }`. Unique, stable uid ≥ 1000.

### New `users` Ansible role (tag: `users`)
Runs on the head, idempotent. Invoked by a normal converge and standalone via `--tags users`:

1. **Head account + shared home.** Create the group + user (fixed uid/gid) and install
   `~/.ssh/authorized_keys` on the head. Because `/home` is BeeGFS, this creates the shared home +
   keys once for the whole cluster. (Account-creation logic moves out of the `common` role into this
   `users` role, so there is one owner.)
2. **Render the `users` runtime overlay.** Generate the overlay's `etc/passwd` and `etc/group` as:
   *(image base system entries, uid < 1000, snapshotted from `/srv/warewulf/chroots/<image>/rootfs`)*
   **+** *(one line per `cluster_users` entry)*. Assign the overlay to the compute/default profile as a
   **runtime** overlay. Then `wwctl overlay build`.
3. Propagation is automatic: `wwclient` applies the rebuilt runtime overlay on each compute node
   within ~60 s. No reboot, no image rebuild.

### Overlay content (compute)
- `/etc/passwd`, `/etc/group` — full files: image system users + cluster users. (Full-file render,
  not append, because nss has no passwd drop-in; the generator always includes uid < 1000 from the
  image base + a sanity check that root/system users are present before writing.)
- Nothing else — home dirs + `authorized_keys` come from BeeGFS `/home`; no shadow (key-only auth).

### Commands (imperative wrappers, run on the head)
- `bin/add-user.sh NAME UID PUBKEY [COMMENT]` — validate (refuse duplicate name/uid), append to
  `cluster_users` in `group_vars`, then `ansible-playbook site.yml --tags users`. Prints a reminder
  to `git commit` the `group_vars` change (so the addition is captured for rebuilds).
- `bin/del-user.sh NAME` — symmetric: remove from `cluster_users`, re-run `--tags users` (re-renders
  the overlay without the user; head account left intact unless `--purge` is passed).

### Removed
- `wwctl image syncuser` from `scripts/ww-build-image.sh`. The overlay becomes the single
  authoritative source of cluster users on compute; the image keeps only its own system users. This
  removes the dual-source (image + overlay) confusion.

## Data flow (adding a user)

```
operator: bin/add-user.sh alice 2002 "ssh-ed25519 AAAA… alice"
  → append to cluster_users (group_vars)                      [git source of truth]
  → ansible --tags users (on head):
       create alice on head → /home/alice on BeeGFS + authorized_keys   [shared instantly]
       render users overlay passwd/group (system + cluster_users)
       wwctl overlay build
  → wwclient on each compute node re-applies runtime overlay (~60 s)    [live, no reboot]
operator: git commit group_vars                              [durable for rebuilds]
```

## Testing

- **Unit (offline):** a test for the overlay renderer — given a base passwd + a `cluster_users`
  list, it emits a passwd/group containing all system users (uid < 1000) plus exactly the cluster
  users, and refuses to write if root/system users are missing (sanity guard).
- **Idempotence:** `--tags users` run twice = no change on the second run (`changed=0`).
- **Integration (live):** `add-user.sh` a throwaway user → within ~90 s, `id <user>` resolves on a
  running compute node (via `srun -N1 id <user>`) with no reboot; `del-user.sh` removes it. Confirm
  a from-scratch path still works: a fresh image build (sans syncuser) + the `users` overlay yields
  resolvable cluster users on a freshly booted node.

## Rollout / migration

1. Land the `users` role + overlay + scripts; remove `syncuser` from the image build.
2. On the live cluster: run `--tags users` once to create the overlay + propagate current
   `cluster_users` (currently empty, so a no-op beyond establishing the overlay). Rebuild the image
   once so it no longer carries syncuser'd users (the stale per-user entry in the image goes away;
   the overlay is authoritative going forward).
3. Document in `operations.md` / tutorial 07: "Add a user = `bin/add-user.sh …` + commit."

## Risks

- **Full-file passwd/group render** could drop system users if the generator is wrong → compute
  breakage. Mitigation: always source uid < 1000 from the current image base + a pre-write sanity
  check (root + key system accounts present), and the 60 s overlay cadence means a bad render is
  caught fast and reverted by re-running with a corrected list.
- **Removing `syncuser`** means a node that boots before the `users` overlay is built would have no
  cluster users; in practice the overlay is built at converge time and is part of the runtime set, so
  this is only a concern during the one-time migration (handled by step 2 above).
