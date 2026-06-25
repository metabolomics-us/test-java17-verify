# Simplify User Management — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Adding a cluster user becomes one command on the head (~60 s, no reboot, no image rebuild) while staying declarative in git.

**Architecture:** A standalone renderer turns `cluster_users` + the image's base accounts into a Warewulf **runtime** overlay (`/etc/passwd` + `/etc/group`); a `users` Ansible role creates head accounts (BeeGFS-shared home) and (re)builds that overlay; `wwclient` (60 s) propagates it live to running compute. `bin/add-user.sh` / `bin/del-user.sh` edit the git-tracked list then apply `--tags users`. `wwctl image syncuser` is removed (the overlay is the single source of cluster users on compute).

**Tech Stack:** Python 3 (stdlib only — renderer + tests, mirrors `scripts/health-classify.py`), Bash (wrappers + tests, mirror `scripts/ww-set-shared-mounts.sh`), Ansible (role on `hosts: head`), Warewulf 4.7 (`wwctl overlay`/`profile`).

## Global Constraints

- Python: **stdlib only** (ansible interpreter is 3.8; no ruamel/pyyaml dependency in scripts).
- `cluster_users` entry shape unchanged: `{ name, uid, comment, pubkey }`; uid unique, stable, ≥ 1000.
- Auth is SSH-key + munge — **no shadow/passwords** delivered to compute.
- Overlay must be a Warewulf **runtime** overlay (re-applied by `wwclient` every 60 s).
- BeeGFS `/home` is shared (head + compute), so homes + `authorized_keys` are created once on the head.
- Run all converge/`wwctl` commands from the **head**. Idempotent: a second `--tags users` run = `changed=0`.
- "System" accounts to always preserve in the overlay passwd/group = uid/gid **< 1000 or ≥ 65000** (keeps root…nobody).

---

## File Structure

- `scripts/render-users-overlay.py` (new) — pure renderer: base passwd/group + users JSON → overlay passwd/group. Unit-tested.
- `scripts/test-render-users-overlay.sh` (new) — unit tests for the renderer.
- `ansible/group_vars/all/users.yml` (new) — `cluster_users` list, moved out of `main.yml` (append-friendly).
- `ansible/roles/users/tasks/main.yml` (new) — head accounts + render overlay + assign runtime overlay + build.
- `ansible/site.yml` (modify) — add a `users` play (`hosts: head`, tag `users`).
- `ansible/roles/common/tasks/main.yml` (modify) — remove the cluster-user account/group/key tasks.
- `ansible/group_vars/all/main.yml` (modify) — remove the `cluster_users` definition (now in `users.yml`).
- `scripts/ww-build-image.sh` (modify) — remove `wwctl image syncuser --write`.
- `bin/add-user.sh`, `bin/del-user.sh` (new) — one-command wrappers.
- `scripts/test-user-wrappers.sh` (new) — offline tests for the wrappers' list-editing.
- `docs/runbooks/operations.md`, `docs/runbooks/tutorial/07-lifecycle.md` (modify) — new procedure.

---

## Task 1: Overlay renderer + unit tests

**Files:**
- Create: `scripts/render-users-overlay.py`
- Test: `scripts/test-render-users-overlay.sh`

**Interfaces:**
- Produces: CLI `render-users-overlay.py --base-passwd P --base-group G --out-dir D` reading a JSON
  array of `{name,uid,comment,pubkey}` on **stdin**; writes `D/etc/passwd` and `D/etc/group`. Exit 0 on
  success; exit 2 (writing nothing) if the base passwd has no uid-0 (root) entry. Used by Task 3.

- [ ] **Step 1: Write the failing test**

Create `scripts/test-render-users-overlay.sh`:
```bash
#!/usr/bin/env bash
# Unit tests for render-users-overlay.py (offline, stdlib only).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
R="$ROOT/scripts/render-users-overlay.py"
fail=0
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/base.passwd" <<EOF
root:x:0:0:root:/root:/bin/bash
daemon:x:2:2:daemon:/sbin:/sbin/nologin
nobody:x:65534:65534:Kernel Overflow User:/:/sbin/nologin
oldcompute:x:1001:1001:stale:/home/oldcompute:/bin/bash
EOF
cat > "$tmp/base.group" <<EOF
root:x:0:
daemon:x:2:
nobody:x:65534:
oldcompute:x:1001:
EOF

check(){ if eval "$2"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }

# Happy path: keep system accounts (<1000 or >=65000), drop stale uid-1000 base user,
# append cluster users.
echo '[{"name":"alice","uid":2002,"comment":"Alice","pubkey":"ssh-ed25519 AAA alice"}]' \
  | python3 "$R" --base-passwd "$tmp/base.passwd" --base-group "$tmp/base.group" --out-dir "$tmp/out"
P="$tmp/out/etc/passwd"; G="$tmp/out/etc/group"
check "root preserved"        "grep -q '^root:x:0:0:' '$P'"
check "daemon preserved"      "grep -q '^daemon:x:2:2:' '$P'"
check "nobody preserved"      "grep -q '^nobody:x:65534:' '$P'"
check "stale base user dropped" "! grep -q '^oldcompute:' '$P'"
check "alice present, uid 2002" "grep -q '^alice:x:2002:2002:Alice:/home/alice:/bin/bash$' '$P'"
check "alice group present"   "grep -q '^alice:x:2002:' '$G'"
check "no shadow written"     "! test -e '$tmp/out/etc/shadow'"

# Sanity guard: base with no root -> exit 2, write nothing.
printf 'daemon:x:2:2:daemon:/sbin:/sbin/nologin\n' > "$tmp/norootbase.passwd"
rm -rf "$tmp/out2"
echo '[]' | python3 "$R" --base-passwd "$tmp/norootbase.passwd" --base-group "$tmp/base.group" --out-dir "$tmp/out2"
rc=$?
check "no-root base refused (exit 2)" "[ $rc -eq 2 ]"
check "no-root base wrote nothing"    "! test -e '$tmp/out2/etc/passwd'"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```
Make it executable: `chmod +x scripts/test-render-users-overlay.sh`.

- [ ] **Step 2: Run the test to verify it fails**

Run: `bash scripts/test-render-users-overlay.sh`
Expected: FAIL (renderer does not exist yet — `python3: can't open file … render-users-overlay.py`).

- [ ] **Step 3: Write the renderer**

Create `scripts/render-users-overlay.py`:
```python
#!/usr/bin/env python3
"""render-users-overlay.py — build a Warewulf overlay's passwd/group for cluster users.

Reads a JSON array of cluster users ({name,uid,comment,pubkey}) on stdin, plus the compute
image's base passwd/group, and writes <out-dir>/etc/{passwd,group} = the base SYSTEM accounts
(uid/gid < 1000 or >= 65000) plus one line per cluster user. Auth is key-based, so no shadow is
written. Refuses (exit 2, writes nothing) if the base passwd has no uid-0 entry — a guard against
shipping a passwd that would strip root/system accounts from compute.
"""
import argparse, json, os, sys

SHELL = "/bin/bash"


def is_system(xid):
    return xid < 1000 or xid >= 65000


def parse_base(path, idfield):
    """Return (system_lines, names, ids) from a passwd/group file, keeping only system entries."""
    lines, names, ids = [], set(), set()
    with open(path) as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split(":")
            if len(parts) < 3:
                continue
            try:
                xid = int(parts[idfield])
            except ValueError:
                continue
            if is_system(xid):
                lines.append(line)
                names.add(parts[0])
                ids.add(xid)
    return lines, names, ids


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-passwd", required=True)
    ap.add_argument("--base-group", required=True)
    ap.add_argument("--out-dir", required=True)
    args = ap.parse_args()

    users = json.load(sys.stdin) or []

    pw_lines, pw_names, pw_ids = parse_base(args.base_passwd, 2)
    gr_lines, gr_names, gr_ids = parse_base(args.base_group, 2)

    # Guard: never ship a passwd without root.
    if 0 not in pw_ids:
        sys.stderr.write("refusing: base passwd has no uid-0 (root) entry\n")
        return 2

    for u in users:
        name, uid = u["name"], int(u["uid"])
        comment = u.get("comment", "")
        if name in pw_names or uid in pw_ids:
            continue  # collision with a system account — skip (add-user.sh prevents real dups)
        pw_lines.append(f"{name}:x:{uid}:{uid}:{comment}:/home/{name}:{SHELL}")
        if name not in gr_names and uid not in gr_ids:
            gr_lines.append(f"{name}:x:{uid}:")

    etc = os.path.join(args.out_dir, "etc")
    os.makedirs(etc, exist_ok=True)
    with open(os.path.join(etc, "passwd"), "w") as fh:
        fh.write("\n".join(pw_lines) + "\n")
    with open(os.path.join(etc, "group"), "w") as fh:
        fh.write("\n".join(gr_lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
```
Make it executable: `chmod +x scripts/render-users-overlay.py`.

- [ ] **Step 4: Run the test to verify it passes**

Run: `bash scripts/test-render-users-overlay.sh`
Expected: `ALL PASS`.

- [ ] **Step 5: Commit**

```bash
git add scripts/render-users-overlay.py scripts/test-render-users-overlay.sh
git commit -m "feat(users): overlay passwd/group renderer + unit tests"
```

---

## Task 2: Move `cluster_users` into its own append-friendly group_vars file

**Files:**
- Create: `ansible/group_vars/all/users.yml`
- Modify: `ansible/group_vars/all/main.yml` (remove the `cluster_users` block)

**Interfaces:**
- Produces: `cluster_users` still resolves for all plays (group_vars/all/* is auto-merged); now lives in
  `users.yml` as a line-per-user list the wrappers (Task 6) can edit.

- [ ] **Step 1: Create `ansible/group_vars/all/users.yml`**

```yaml
---
# Cluster users — managed by bin/add-user.sh / bin/del-user.sh and applied with
# `ansible-playbook site.yml --tags users`. One entry per line so the wrappers can edit safely.
# Each: { name, uid (unique + STABLE, >=1000 — BeeGFS ownership depends on it), comment, pubkey }
cluster_users: []
```

- [ ] **Step 2: Remove the `cluster_users` block from `ansible/group_vars/all/main.yml`**

Delete these lines (the `# ---- Filled in Task 19 ----` block):
```yaml
# ---- Filled in Task 19 ----
cluster_users: []
# cluster_users:
#   - { name: dpedrosa, uid: 2001, comment: "Diego Pedrosa",
#       pubkey: "ssh-ed25519 AAAA... dpedrosa@ucdavis.edu" }
```
Leave the surrounding `ecr_account_id` / `beegfs_storage_ready` content intact.

- [ ] **Step 3: Verify the variable still resolves**

Run: `cd ansible && ansible -i inventory/hosts.ini head -m debug -a "var=cluster_users" --vault-password-file ~/.fiehnlab-vault-pass 2>/dev/null | tail -5`
Expected (run on the head): `"cluster_users": []` (defined exactly once; no "duplicate" or undefined).

- [ ] **Step 4: Commit**

```bash
git add ansible/group_vars/all/users.yml ansible/group_vars/all/main.yml
git commit -m "refactor(users): move cluster_users to its own group_vars file"
```

---

## Task 3: `users` Ansible role + site.yml wiring

**Files:**
- Create: `ansible/roles/users/tasks/main.yml`
- Modify: `ansible/site.yml`

**Interfaces:**
- Consumes: `cluster_users` (Task 2); `render-users-overlay.py` (Task 1); `warewulf_image_name`,
  `cluster_repo_dir` group_vars.
- Produces: tag `users`; the `users` runtime overlay on the `default` profile carrying cluster
  passwd/group; head accounts + BeeGFS homes. Idempotent.

- [ ] **Step 1: Write the role**

Create `ansible/roles/users/tasks/main.yml`:
```yaml
---
# Cluster users: head accounts (BeeGFS-shared home) + a Warewulf RUNTIME overlay carrying
# passwd/group for compute. wwclient (60s) propagates the overlay live — no reboot, no image rebuild.
- name: Cluster groups (fixed gid)
  ansible.builtin.group:
    name: "{{ item.name }}"
    gid: "{{ item.uid }}"
  loop: "{{ cluster_users | default([]) }}"
  loop_control: { label: "{{ item.name }}" }
  tags: [users]

- name: Cluster users (fixed uid/gid so BeeGFS ownership agrees fleet-wide; home on BeeGFS /home)
  ansible.builtin.user:
    name: "{{ item.name }}"
    uid: "{{ item.uid }}"
    group: "{{ item.name }}"
    comment: "{{ item.comment | default('') }}"
    shell: /bin/bash
    home_mode: "0700"
  loop: "{{ cluster_users | default([]) }}"
  loop_control: { label: "{{ item.name }}" }
  tags: [users]

- name: Authorized keys
  ansible.posix.authorized_key:
    user: "{{ item.name }}"
    key: "{{ item.pubkey }}"
  loop: "{{ cluster_users | default([]) }}"
  loop_control: { label: "{{ item.name }}" }
  when: item.pubkey is defined and item.pubkey | length > 0
  tags: [users]

- name: Ensure the 'users' Warewulf overlay exists
  ansible.builtin.command: wwctl overlay create users
  register: ov_create
  changed_when: "'created' in ov_create.stdout | lower"
  failed_when: ov_create.rc != 0 and 'exists' not in (ov_create.stdout + ov_create.stderr) | lower
  tags: [users]

- name: Render passwd/group into the 'users' overlay (from cluster_users + image base accounts)
  ansible.builtin.command:
    cmd: >-
      ./scripts/render-users-overlay.py
      --base-passwd /srv/warewulf/chroots/{{ warewulf_image_name }}/rootfs/etc/passwd
      --base-group  /srv/warewulf/chroots/{{ warewulf_image_name }}/rootfs/etc/group
      --out-dir     /var/lib/warewulf/overlays/users/rootfs
    chdir: "{{ cluster_repo_dir | default('/root/cluster') }}"
    stdin: "{{ cluster_users | default([]) | to_json }}"
  register: render
  changed_when: true
  tags: [users]

- name: Ensure 'users' is in the default profile runtime overlays + rebuild
  ansible.builtin.shell: |
    set -euo pipefail
    cur="$(wwctl profile list default --all 2>/dev/null \
            | awk -F'[][]' '/RuntimeOverlay/ {print $2}' | tr -d ' ')"
    case ",$cur," in
      *,users,*) : ;;                                   # already present
      *) new="${cur:+$cur,}users"
         wwctl profile set --yes default --runtime-overlays "$new" ;;
    esac
    wwctl overlay build
  register: ov_assign
  changed_when: "'users' not in (ov_assign.stdout | default(''))"
  tags: [users]
```

> **Step 1a note (for the implementer):** the runtime-overlay assignment uses a `shell` task because it
> must read the current overlay list and append `users` without clobbering existing entries. Verify the
> `awk -F'[][]'` extraction against real output in Step 3 and adjust if the local `wwctl profile list
> --all` formats the field differently (it prints `RuntimeOverlay  [a,b,c]`).

- [ ] **Step 2: Wire the role into site.yml**

Add this play to `ansible/site.yml` after the head play (before the storage play):
```yaml
- name: Cluster users (head accounts + live Warewulf users overlay)
  hosts: head
  tags: [users]
  roles:
    - { role: users, tags: [users] }
```

- [ ] **Step 3: Syntax check + live idempotence (on the head)**

Run (locally): `cd ansible && ansible-playbook --syntax-check site.yml`
Expected: `playbook: site.yml` (exit 0).

Then on the head, after pulling this branch:
```bash
cd /root/cluster/ansible
ansible-playbook site.yml --tags users          # first run
ansible-playbook site.yml --tags users          # second run
```
Expected: second run `changed=0` for kvm-node-12. Confirm overlay assigned:
`wwctl profile list default --all | grep -i RuntimeOverlay` shows `users`.

- [ ] **Step 4: Commit**

```bash
git add ansible/roles/users/tasks/main.yml ansible/site.yml
git commit -m "feat(users): users role — head accounts + live Warewulf users overlay"
```

---

## Task 4: Remove cluster-user creation from the `common` role

**Files:**
- Modify: `ansible/roles/common/tasks/main.yml`

**Interfaces:**
- Consumes: nothing new. Produces: `common` no longer creates cluster users (the `users` role owns it).

- [ ] **Step 1: Delete the three cluster-user tasks from `ansible/roles/common/tasks/main.yml`**

Remove exactly these tasks (the `Cluster groups`, `Cluster users (fixed uid/gid …)`, and
`Authorized keys` tasks that `loop: "{{ cluster_users }}"`). Leave the `node_exporter` section and
everything else intact.

- [ ] **Step 2: Syntax check**

Run: `cd ansible && ansible-playbook --syntax-check site.yml`
Expected: exit 0.

- [ ] **Step 3: Grep to confirm `common` no longer references cluster_users**

Run: `grep -n cluster_users ansible/roles/common/tasks/main.yml || echo "clean"`
Expected: `clean`.

- [ ] **Step 4: Commit**

```bash
git add ansible/roles/common/tasks/main.yml
git commit -m "refactor(users): move cluster-user creation out of common into the users role"
```

---

## Task 5: Remove `wwctl image syncuser` from the image build

**Files:**
- Modify: `scripts/ww-build-image.sh`

**Interfaces:**
- Produces: the compute image carries only its own system accounts; cluster users come from the
  overlay (Task 3).

- [ ] **Step 1: Remove the syncuser line**

In `scripts/ww-build-image.sh`, delete the line:
```bash
run wwctl image syncuser --write "$IMAGE"
```
(Leave the final `run wwctl image build "$IMAGE"`.) Update the nearby `# 10. Users …` comment to:
```bash
# 10. Final build. Cluster users are NOT baked in — they ship via the 'users' runtime overlay
#     (scripts/render-users-overlay.py + roles/users), so they propagate live without an image rebuild.
```

- [ ] **Step 2: Verify (dry-run shows no syncuser)**

Run: `HEAD_IP=192.168.5.31 DNS="8.8.8.8" DRY_RUN=1 scripts/ww-build-image.sh 2>&1 | grep -c syncuser`
Expected: `0`.

- [ ] **Step 3: Commit**

```bash
git add scripts/ww-build-image.sh
git commit -m "refactor(users): drop image syncuser — users overlay is authoritative on compute"
```

---

## Task 6: `add-user.sh` / `del-user.sh` wrappers + offline tests

**Files:**
- Create: `bin/add-user.sh`, `bin/del-user.sh`
- Test: `scripts/test-user-wrappers.sh`

**Interfaces:**
- Consumes: `ansible/group_vars/all/users.yml` (Task 2); applies `site.yml --tags users` (Task 3).
- Produces: `bin/add-user.sh NAME UID PUBKEY [COMMENT]`, `bin/del-user.sh NAME [--purge]`. Both edit the
  list via a shared `--edit-only` mode (so tests can exercise list editing without running Ansible).

- [ ] **Step 1: Write the failing test**

Create `scripts/test-user-wrappers.sh`:
```bash
#!/usr/bin/env bash
# Offline tests for add/del-user list editing (USERS_FILE override, --edit-only: no ansible).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
UF="$tmp/users.yml"
printf -- '---\ncluster_users: []\n' > "$UF"
fail=0
check(){ if eval "$2"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }

USERS_FILE="$UF" "$ROOT/bin/add-user.sh" --edit-only alice 2002 "ssh-ed25519 AAA alice" "Alice"
check "alice appended"      "grep -q 'name: alice' '$UF'"
check "alice uid present"   "grep -q 'uid: 2002' '$UF'"
check "[] collapsed to list" "! grep -q 'cluster_users: \[\]' '$UF'"

# duplicate name refused (non-zero, no second line)
USERS_FILE="$UF" "$ROOT/bin/add-user.sh" --edit-only alice 2003 "ssh-ed25519 AAA alice2" "Dup"; rc=$?
check "dup name refused"    "[ $rc -ne 0 ]"
check "no dup line"         "[ $(grep -c 'name: alice' "$UF") -eq 1 ]"

# duplicate uid refused
USERS_FILE="$UF" "$ROOT/bin/add-user.sh" --edit-only bob 2002 "ssh-ed25519 AAA bob"; rc=$?
check "dup uid refused"     "[ $rc -ne 0 ]"

# add a second valid user, then delete the first
USERS_FILE="$UF" "$ROOT/bin/add-user.sh" --edit-only bob 2003 "ssh-ed25519 AAA bob"
check "bob appended"        "grep -q 'name: bob' '$UF'"
USERS_FILE="$UF" "$ROOT/bin/del-user.sh" --edit-only alice
check "alice removed"       "! grep -q 'name: alice' '$UF'"
check "bob remains"         "grep -q 'name: bob' '$UF'"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```
`chmod +x scripts/test-user-wrappers.sh`.

- [ ] **Step 2: Run the test to verify it fails**

Run: `bash scripts/test-user-wrappers.sh`
Expected: FAIL (`bin/add-user.sh` does not exist).

- [ ] **Step 3: Write `bin/add-user.sh`**

```bash
#!/usr/bin/env bash
# add-user.sh — add a cluster user: append to group_vars/all/users.yml, then apply `--tags users`
# (live to compute via the users overlay; ~60s, no reboot). Run on the head.
#   bin/add-user.sh NAME UID PUBKEY [COMMENT]
#   bin/add-user.sh --edit-only NAME UID PUBKEY [COMMENT]   # edit the list only (no ansible)
set -euo pipefail
EDIT_ONLY=0; [ "${1:-}" = "--edit-only" ] && { EDIT_ONLY=1; shift; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
USERS_FILE="${USERS_FILE:-$ROOT/ansible/group_vars/all/users.yml}"

NAME="${1:?usage: add-user.sh NAME UID PUBKEY [COMMENT]}"
UID_="${2:?need uid (>=1000, unique, stable)}"
PUBKEY="${3:?need ssh pubkey}"
COMMENT="${4:-}"

[[ "$NAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "bad user name: $NAME" >&2; exit 1; }
[[ "$UID_" =~ ^[0-9]+$ ]] && [ "$UID_" -ge 1000 ] || { echo "uid must be an integer >=1000" >&2; exit 1; }
grep -qE "name:[[:space:]]*$NAME([[:space:],}]|$)" "$USERS_FILE" && { echo "user '$NAME' already present" >&2; exit 1; }
grep -qE "uid:[[:space:]]*$UID_([[:space:],}]|$)" "$USERS_FILE" && { echo "uid $UID_ already in use" >&2; exit 1; }

# Collapse `cluster_users: []` to a block list on first add.
sed -i -E 's/^cluster_users:[[:space:]]*\[\][[:space:]]*$/cluster_users:/' "$USERS_FILE"
printf '  - { name: %s, uid: %s, comment: "%s", pubkey: "%s" }\n' "$NAME" "$UID_" "$COMMENT" "$PUBKEY" >> "$USERS_FILE"
echo "added $NAME (uid $UID_) to $USERS_FILE"

[ "$EDIT_ONLY" = 1 ] && exit 0
cd "$ROOT/ansible"
ansible-playbook site.yml --tags users
echo "applied. user is live on the head now and on compute within ~60s. Commit: git add $USERS_FILE && git commit -m 'users: add $NAME'"
```
`chmod +x bin/add-user.sh`.

- [ ] **Step 4: Write `bin/del-user.sh`**

```bash
#!/usr/bin/env bash
# del-user.sh — remove a cluster user from group_vars/all/users.yml, then re-apply `--tags users`
# (drops them from the compute overlay). The head account is left in place unless --purge. Run on head.
#   bin/del-user.sh NAME [--purge]
#   bin/del-user.sh --edit-only NAME      # edit the list only (no ansible)
set -euo pipefail
EDIT_ONLY=0; [ "${1:-}" = "--edit-only" ] && { EDIT_ONLY=1; shift; }
PURGE=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
USERS_FILE="${USERS_FILE:-$ROOT/ansible/group_vars/all/users.yml}"
NAME="${1:?usage: del-user.sh NAME [--purge]}"
[ "${2:-}" = "--purge" ] && PURGE=1

grep -qE "name:[[:space:]]*$NAME([[:space:],}]|$)" "$USERS_FILE" || { echo "user '$NAME' not in $USERS_FILE" >&2; exit 1; }
sed -i -E "/name:[[:space:]]*$NAME([[:space:],}]|$)/d" "$USERS_FILE"
echo "removed $NAME from $USERS_FILE"

[ "$EDIT_ONLY" = 1 ] && exit 0
cd "$ROOT/ansible"
ansible-playbook site.yml --tags users
if [ "$PURGE" = 1 ]; then
  echo "NOTE: --purge requested. Remove the head account + home manually if desired:"
  echo "  userdel -r $NAME   # deletes /home/$NAME on BeeGFS — irreversible"
fi
echo "applied. Commit: git add $USERS_FILE && git commit -m 'users: remove $NAME'"
```
`chmod +x bin/del-user.sh`.

- [ ] **Step 5: Run the test to verify it passes**

Run: `bash scripts/test-user-wrappers.sh`
Expected: `ALL PASS`.

- [ ] **Step 6: Commit**

```bash
git add bin/add-user.sh bin/del-user.sh scripts/test-user-wrappers.sh
git commit -m "feat(users): add-user.sh / del-user.sh wrappers + offline tests"
```

---

## Task 7: Docs — new add-a-user procedure

**Files:**
- Modify: `docs/runbooks/operations.md`, `docs/runbooks/tutorial/07-lifecycle.md`

**Interfaces:** none (docs).

- [ ] **Step 1: Replace the "Add a user" section in `operations.md`**

Replace the current numbered "Add a user" steps with:
```markdown
## Add a user
One command on the head (live to compute in ~60 s, no reboot, no image rebuild):
    bin/add-user.sh NAME UID PUBKEY [COMMENT]      # uid: unique, stable, >=1000
Then commit the list so it survives a rebuild: `git add ansible/group_vars/all/users.yml && git commit`.
Remove with `bin/del-user.sh NAME` (add `--purge` to also drop the head account + BeeGFS home).
Mechanism: the user is appended to `cluster_users`, created on the head (home on BeeGFS), and rendered
into the `users` Warewulf runtime overlay; `wwclient` applies it to running compute within ~60 s.
`sacctmgr` is optional (no association enforcement).
```

- [ ] **Step 2: Update the `07-lifecycle.md` user reference**

If `07-lifecycle.md` documents adding users via `cluster_users` + image rebuild, replace that with a
pointer to `bin/add-user.sh` (same one-command flow as above). If it has no user section, add a short
"## Add / remove a user" section with the `bin/add-user.sh` / `bin/del-user.sh` one-liners.

- [ ] **Step 3: Commit**

```bash
git add docs/runbooks/operations.md docs/runbooks/tutorial/07-lifecycle.md
git commit -m "docs(users): one-command add-user.sh procedure (live, no reboot)"
```

---

## Task 8: Live rollout + end-to-end validation

**Files:** none (operational; run on the cluster from this branch).

**Interfaces:** validates Tasks 1–6 on real hardware.

- [ ] **Step 1: Get the branch on the head + establish the overlay**

```bash
# workstation: push branch to head, checkout there (head can't fetch GitHub)
git push root@192.168.5.31:/root/cluster feat/simplify-user-management
ssh root@192.168.5.31 'cd /root/cluster && git checkout feat/simplify-user-management'
# head: build the users overlay from the (currently empty) list
ssh root@192.168.5.31 'cd /root/cluster/ansible && ansible-playbook site.yml --tags users'
```
Expected: `failed=0`; `wwctl profile list default --all | grep -i RuntimeOverlay` includes `users`.

- [ ] **Step 2: Rebuild the image without syncuser (one-time)**

```bash
ssh root@192.168.5.31 'cd /root/cluster/ansible && ansible-playbook site.yml --tags image'
```
Expected: `failed=0`. (Image no longer bakes cluster users; the stale `diego` entry is gone.)

- [ ] **Step 3: Live add — verify propagation without reboot**

```bash
ssh root@192.168.5.31 'cd /root/cluster && bin/add-user.sh cwtest 4099 "ssh-ed25519 AAAATESTKEY cwtest" "CW Test"'
# wait ~75s for wwclient, then check a running compute node resolves the user (no reboot):
ssh root@192.168.5.31 "sleep 75; srun -N1 -p compute id cwtest"
```
Expected: `uid=4099(cwtest) gid=4099(cwtest) groups=4099(cwtest)` from a compute node.

- [ ] **Step 4: Live remove**

```bash
ssh root@192.168.5.31 'cd /root/cluster && bin/del-user.sh cwtest --purge && userdel -r cwtest 2>/dev/null; true'
ssh root@192.168.5.31 "sleep 75; srun -N1 -p compute id cwtest 2>&1 | tail -1"
```
Expected: `id: 'cwtest': no such user` from compute (overlay no longer carries it).

- [ ] **Step 5: Ship** — open the PR and merge via the normal flow; sync the head back to `main`.

```bash
git push -u origin feat/simplify-user-management
gh pr create --fill
```

---

## Self-review notes (plan vs spec)

- Live propagation (no reboot/rebuild): Task 3 (runtime overlay) + Task 8 Step 3 verify. ✓
- One command + git source of truth: Task 6 (wrappers edit `users.yml`) + Task 2. ✓
- Single owner for accounts: Task 3 adds, Task 4 removes from `common`. ✓
- Remove `syncuser`: Task 5. ✓
- Renderer full-passwd with root sanity guard: Task 1 (test covers the refusal). ✓
- Storage not required: role runs `hosts: head` only; overlay targets compute. ✓
- `del-user`: Task 6. ✓  Docs: Task 7. ✓  Offline tests for renderer + wrappers: Tasks 1, 6. ✓
