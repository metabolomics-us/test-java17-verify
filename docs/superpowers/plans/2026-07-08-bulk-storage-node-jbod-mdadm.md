# Bulk BeeGFS Storage Node (JBOD + mdadm RAID6) Implementation Plan

> **For agentic workers:** This is a **hybrid** plan — Part A (Tasks 1-6) is ordinary
> Ansible/repo work, verifiable with `ansible-playbook --check` and idempotency re-runs, no
> physical hardware required. Part B (Tasks 7-11) is an **operator-in-the-loop, live-hardware
> runbook** — the new node (`eclipse`) must be racked, cabled, and reachable over IPMI before any
> Part B step runs. REQUIRED SUB-SKILL for Part A: superpowers:subagent-driven-development or
> superpowers:executing-plans. Part B steps use checkbox (`- [ ]`) syntax but are **not**
> independently dispatchable to a fresh subagent — they depend on the operator's physical actions
> (power-on, IPMI access) between steps. Do not batch past a failed GATE in Part B.

**Goal:** Add a third BeeGFS storage node (`eclipse`: Supermicro SC846, LSI/Avago MegaRAID SAS
9380-4i4e, 24× 10TB SAS HDDs) as a storage-only, unmirrored bulk-capacity tier — using controller
JBOD mode (already configured by the operator in the controller ROM utility) + Linux mdadm RAID6
for disk-level redundancy, since this node has no BeeGFS buddy-mirror partner.

**Architecture:** The existing two storage nodes (kvm-node-10/11) each run BeeGFS meta+storage on
a single NVMe disk with zero local RAID, relying entirely on BeeGFS buddy mirroring across the
pair for redundancy. The new node inverts that: 24 spinning disks behind a hardware RAID
controller already switched to per-disk JBOD/pass-through mode, hardware RAID6 (via mdadm) is the
*only* redundancy layer, BeeGFS runs storage-only (no meta — kept on the fast existing NVMe pair),
and its two resulting storage targets are placed in a **separate BeeGFS storage pool** ("bulk") so
they are never silently used for default file placement alongside the mirrored 101/201 targets.
The `storage` Ansible role gains a `beegfs_disk_layout` switch (`nvme_single` | `mdadm_raid6`) and
a `beegfs_run_meta` switch so node-10/11 are untouched by this work (verified via `--check`
no-op).

**Tech Stack:** Rocky Linux 9, Ansible (`site.yml` + `playbooks/add-storage.yml`), BeeGFS 7.4.6
(storage pools, no buddy mirror for this node), mdadm (software RAID6), XFS, smartmontools
(SMART health via the `megaraid` passthrough), Prometheus node_exporter textfile collector.

## Global Constraints

- **Never commit to `main`.** All work in this plan happens on branch
  `feat/bulk-storage-node-jbod-mdadm`, created before Task 1.
- **Credentials are never stored.** IPMI/BMC passwords for `eclipse` are entered interactively
  when needed in Part B, never written to a file in the repo. Marked `🔑 CREDENTIAL` at each point
  of use.
- **Existing storage nodes (kvm-node-10/11) must be unaffected.** Every Part A task that touches
  `ansible/roles/storage/` ends with a `--check` (or real, idempotent) run against
  `kvm-node-10,kvm-node-11` proving zero changes.
- **Node identity is fixed, not computed.** The new node is named `eclipse` — it does **not**
  follow the `kvm-node-N` convention, so nothing in this plan may derive its address from its
  name. Cluster IP `192.168.5.160`, BMC/IPMI IP `192.168.40.234` (both given directly by the
  operator; the existing "BMC = same last octet as cluster IP" convention documented for
  kvm-node-10/11 does **not** hold here — `.160` vs `.234` are unrelated). The 10G NIC MAC is the
  only fact still unknown until Task 7 (live). `ansible/playbooks/add-storage.yml` currently
  computes its SSH-wait target IP by parsing the trailing digits out of the node name
  (`192.168.5.{{19 + node.split('-')[-1]|int}}`) — that parse throws on `eclipse` (no trailing
  int). Task 5 fixes this to read `hostvars[node].ansible_host` instead, which also works for
  every existing numbered node.
- **JBOD is already configured — no Ansible automation for it.** The operator has already put the
  9380-4i4e controller into per-physical-disk JBOD/pass-through mode via the controller's ROM
  configuration utility (true JBOD state, not RAID0-per-disk — confirmed in the prior
  conversation this plan followed from). This plan contains **no** task that installs `storcli64`
  or issues any `set jbod=on` command. Part B's Task 8 verifies the resulting raw disks are
  visible to Rocky 9 via `lsblk`/`/dev/disk/by-id`, nothing more.
- **No accidental buddy-mirror pairing.** `ansible/playbooks/add-storage.yml`'s existing final task
  unconditionally runs `beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage --force`.
  Running it unmodified against `eclipse` would attempt to pair its two unmirrored targets with
  each other (same-node "mirroring" that protects against nothing, since both halves live in one
  chassis). Task 5 gates that task behind a new `mirror_pair` var (default `true`, preserving
  today's behavior) and Task 7 invokes the playbook with `-e mirror_pair=no`.
- **This node deviates from the cluster's redundancy model — document it.** Task 6 updates
  `docs/architecture.md` to state plainly that the bulk pool has no cross-node failure protection;
  a whole-chassis failure (PSU, controller, motherboard) loses that pool's data until/unless a
  matching second node is added later for buddy mirroring.

---

## Part A — Repo changes (no hardware required)

### Task 1: Add disk-layout and meta-optional switches to the storage role

**Files:**
- Modify: `ansible/group_vars/storage.yml`
- Create: `ansible/roles/storage/tasks/disk-nvme.yml`
- Modify: `ansible/roles/storage/tasks/main.yml`

**Why:** Today `main.yml` hardcodes the NVMe wipe/partition/mount block and always runs
`beegfs-setup-meta` + a single `beegfs-setup-storage` call for one target
(`/data/beegfs/storage`, id `<node>01`). The new node needs a different disk layout (mdadm RAID6,
Task 2), no meta service, and two storage targets. This task extracts the current NVMe path into
its own file gated by a new `beegfs_disk_layout` var, gates meta setup behind `beegfs_run_meta`,
and turns the single storage-init call into a loop over a `beegfs_storage_targets` list — with
defaults that reproduce today's exact behavior for kvm-node-10/11.

- [ ] **Step 1: Add the new defaults to `ansible/group_vars/storage.yml`**

```yaml
---
# BeeGFS numeric service IDs must be unique and stable per node
beegfs_ids:
  kvm-node-10: 1
  kvm-node-11: 2
  eclipse: 3
# Keep IDs single-digit (1-9): storage target id is <id><suffix> (101, 201, 301, ...); a 2-digit
# id would make a 4-digit target.

# ---- Per-node disk layout + role switches (default = today's single-NVMe nodes) ----
# beegfs_disk_layout: nvme_single (default, node-10/11) | mdadm_raid6 (bulk HDD nodes)
beegfs_disk_layout: nvme_single
# beegfs_run_meta: whether this node also runs beegfs-meta. Bulk HDD capacity nodes should NOT
# host metadata (small, latency-sensitive I/O belongs on the existing fast NVMe pair).
beegfs_run_meta: true
# beegfs_storage_targets: one entry per BeeGFS storage target this node contributes. Default
# reproduces the current single-target-per-node behavior exactly (target id = <beegfs id>01).
beegfs_storage_targets:
  - path: /data/beegfs/storage
    suffix: "01"
```

- [ ] **Step 2: Create `ansible/roles/storage/tasks/disk-nvme.yml`** — move the existing
      wipe/partition/filesystem/mount block here verbatim (currently `main.yml` lines ~92-176):

```yaml
---
# ---- NVMe single-disk layout (nvme_single) ----
# Bare-metal data-disk wipe (flag-gated; OFF by default). A from-scratch rebuild (Plan B)
# reinstalls the OS but the BeeGFS data disk (nvme0n1) survives, so a stale format.conf from the
# previous cluster generation lingers. That makes beegfs-setup-{meta,storage} skip (their
# `creates: format.conf` guard) while the freshly installed package conf stays unpopulated — the
# daemons then fail ("No metadata storage directory specified" / "No storage target directories
# defined") and never register. Set `storage_wipe=true` to zero the disk so the partition + setup
# tasks below run truly fresh. DESTRUCTIVE: only pass the flag on a disposable-data rebuild.
- name: Wipe stale BeeGFS data disk (storage_wipe only — DESTRUCTIVE)
  when: storage_wipe | default(false) | bool
  block:
    - name: Ensure gdisk present (for sgdisk --zap-all)
      ansible.builtin.dnf:
        name: gdisk
        state: present

    - name: Stop BeeGFS daemons before wipe (ignore if absent/failed)
      ansible.builtin.systemd:
        name: "{{ item }}"
        state: stopped
      loop: [beegfs-client, beegfs-helperd, beegfs-storage, beegfs-meta]
      failed_when: false

    - name: Unmount BeeGFS data filesystems (ignore if not mounted)
      ansible.posix.mount:
        path: "{{ item }}"
        state: unmounted
      loop: [/data/beegfs/meta, /data/beegfs/storage]

    - name: Zap nvme0n1 — filesystem signatures + GPT (primary and backup)
      ansible.builtin.shell: |
        set -euo pipefail
        for p in /dev/nvme0n1p1 /dev/nvme0n1p2; do
          [ -b "$p" ] && wipefs -a "$p" || true
        done
        wipefs -a /dev/nvme0n1 || true
        sgdisk --zap-all /dev/nvme0n1
        partprobe /dev/nvme0n1 || true
      changed_when: true

# ---- NVMe layout (spec §5.3): p1 meta 100GiB ext4, p2 storage rest xfs ----
# A single deterministic parted call builds the whole GPT layout atomically. The
# community.general.parted module produced an msdos table + scrambled partitions across reruns
# (label:gpt didn't take, p2 never registered), so we use the parted CLI directly. Guarded to
# only run on a BLANK disk (the buildout wipes stale nvme0n1 first) — never clobbers a live FS.
# `storage_wipe` forces it too: gathered facts predate the wipe above, so the partition count is
# stale within this run — the flag means "the disk was just zeroed, repartition it."
- name: Partition nvme0n1 — GPT p1=100GiB meta, p2=rest storage (blank-disk only)
  ansible.builtin.command:
    cmd: parted -s -a optimal /dev/nvme0n1 mklabel gpt mkpart meta ext4 1MiB 100GiB mkpart storage xfs 100GiB 100%
  when: >-
    (storage_wipe | default(false) | bool)
    or (ansible_devices.nvme0n1.partitions | default({}) | length == 0)

- name: Settle partition device nodes (parted's reread can lag the /dev/nvme0n1pN nodes)
  ansible.builtin.command: partprobe /dev/nvme0n1
  changed_when: false

- name: Wait for nvme0n1 partition device nodes to appear
  ansible.builtin.wait_for:
    path: "{{ item }}"
    timeout: 30
  loop:
    - /dev/nvme0n1p1
    - /dev/nvme0n1p2

- name: Filesystems (non-destructive if already formatted)
  community.general.filesystem:
    dev: "{{ item.dev }}"
    fstype: "{{ item.fs }}"
  loop:
    - { dev: /dev/nvme0n1p1, fs: ext4 }   # ext4 recommended for beegfs metadata
    - { dev: /dev/nvme0n1p2, fs: xfs }

- name: Mounts
  ansible.posix.mount:
    src: "{{ item.dev }}"
    path: "{{ item.path }}"
    fstype: "{{ item.fs }}"
    opts: noatime
    state: mounted
  loop:
    - { dev: /dev/nvme0n1p1, path: /data/beegfs/meta, fs: ext4 }
    - { dev: /dev/nvme0n1p2, path: /data/beegfs/storage, fs: xfs }
```

- [ ] **Step 3: Edit `ansible/roles/storage/tasks/main.yml`** — replace the block that used to
      contain the wipe/partition/filesystem/mount tasks (everything between the "Bare-metal
      data-disk wipe" comment and the "Connection auth secret" task) with:

```yaml
# ---- Disk layout (nvme_single = node-10/11 today; mdadm_raid6 = bulk HDD nodes, Task 2) ----
- name: Configure NVMe single-disk layout
  ansible.builtin.include_tasks: disk-nvme.yml
  when: beegfs_disk_layout == "nvme_single"

- name: Configure JBOD + mdadm RAID6 layout
  ansible.builtin.include_tasks: disk-mdadm-raid6.yml
  when: beegfs_disk_layout == "mdadm_raid6"
```

  (`disk-mdadm-raid6.yml` doesn't exist yet — created in Task 2. This task file will fail to
  parse until Task 2 lands; that's fine, they ship together in one branch before any converge
  runs.)

- [ ] **Step 4: Edit the meta-init block in `main.yml`** — find:

```yaml
- name: Initialize meta service
  ansible.builtin.command: >
    /opt/beegfs/sbin/beegfs-setup-meta -p /data/beegfs/meta
    -s {{ beegfs_ids[inventory_hostname] }} -m {{ head_ip }}
  args:
    creates: /data/beegfs/meta/format.conf
```

  Replace with:

```yaml
- name: Initialize meta service
  ansible.builtin.command: >
    /opt/beegfs/sbin/beegfs-setup-meta -p /data/beegfs/meta
    -s {{ beegfs_ids[inventory_hostname] }} -m {{ head_ip }}
  args:
    creates: /data/beegfs/meta/format.conf
  when: beegfs_run_meta | bool
```

- [ ] **Step 5: Edit the storage-init block in `main.yml`** — find:

```yaml
- name: Initialize storage service (target id = <node-id>01)
  ansible.builtin.command: >
    /opt/beegfs/sbin/beegfs-setup-storage -p /data/beegfs/storage
    -s {{ beegfs_ids[inventory_hostname] }}
    -i {{ beegfs_ids[inventory_hostname] }}01 -m {{ head_ip }}
  args:
    creates: /data/beegfs/storage/format.conf
```

  Replace with a loop over `beegfs_storage_targets` (defaults to the same single target, same id,
  for node-10/11 — no behavior change there):

```yaml
- name: Initialize storage service (one call per target in beegfs_storage_targets)
  ansible.builtin.command: >
    /opt/beegfs/sbin/beegfs-setup-storage -p {{ item.path }}
    -s {{ beegfs_ids[inventory_hostname] }}
    -i {{ beegfs_ids[inventory_hostname] }}{{ item.suffix }} -m {{ head_ip }}
  args:
    creates: "{{ item.path }}/format.conf"
  loop: "{{ beegfs_storage_targets }}"
```

- [ ] **Step 6: Edit the "meta + storage running" and stale-registration-check tasks in
      `main.yml`** so meta only starts when `beegfs_run_meta` is true. Find:

```yaml
- name: meta + storage running
  ansible.builtin.systemd:
    name: "{{ item }}"
    enabled: true
    state: started
  loop: [beegfs-meta, beegfs-storage]
```

  Replace with:

```yaml
- name: meta + storage running
  ansible.builtin.systemd:
    name: "{{ item }}"
    enabled: true
    state: started
  loop: "{{ (['beegfs-meta'] if beegfs_run_meta else []) + ['beegfs-storage'] }}"
```

  Note the parentheses around the ternary — `['beegfs-meta'] if beegfs_run_meta else [] +
  ['beegfs-storage']` (no parens) is a trap: Jinja/Python binds `+` tighter than the bare
  `else` branch reads visually, so the `else` arm evaluates to `[] + ['beegfs-storage']` and the
  `if` arm is just `['beegfs-meta']` — meaning when `beegfs_run_meta` is true the list is
  `['beegfs-meta']` alone and `beegfs-storage` silently never starts. Always wrap the
  conditional half in parens: `(['beegfs-meta'] if beegfs_run_meta else []) + ['beegfs-storage']`.

  And find the two later `loop: [beegfs-meta, beegfs-storage]` restart tasks ("Restart
  beegfs-meta + beegfs-storage if not registered" and "...to apply the offline timeout") —
  apply the same parenthesized `{{ (['beegfs-meta'] if beegfs_run_meta else []) + ['beegfs-storage'] }}`
  loop expression to both.

  **Later correction (final whole-branch review):** the "Restart ... if not registered" task's
  own `when:` condition also needed generalizing, separately from the loop-expression fix above.
  As originally written it only ever checked target suffix `'01'`:
  `(beegfs_ids[inventory_hostname] | string ~ '01') not in ctl_pre_check.stdout` — correct for a
  single-target node (kvm-node-10/11) but silently blind to a second target on a multi-target
  bulk node like `eclipse` (targets `301` and `302`): if `301` registered but `302` didn't, the
  condition still evaluated false and skipped the needed restart. Fixed to check ALL of the
  node's target suffixes via `beegfs_storage_targets`, generalizing from a single hardcoded
  suffix to "any missing target":

```yaml
  when: >
    ctl_pre_check.rc == 0 and
    (beegfs_storage_targets
      | map(attribute='suffix')
      | map('regex_replace', '^', beegfs_ids[inventory_hostname] | string)
      | reject('in', ctl_pre_check.stdout) | list | length > 0)
```

  Verified via a standalone simulated `ctl_pre_check.stdout` containing only target `301` (not
  `302`): the new expression correctly evaluates `true` (restart needed), where the old
  suffix-`'01'`-only check evaluated `false` (would have wrongly skipped the restart) on the same
  input. With both `301` and `302` present, the new expression correctly evaluates `false`.

- [ ] **Step 7: Verify node-10/11 are unaffected (idempotency check)**

Run from the head:
```bash
ansible-playbook site.yml --tags storage --limit kvm-node-10,kvm-node-11 --check --diff
```
GATE: `changed=0` for both hosts, no diff output. `beegfs_disk_layout` and `beegfs_run_meta`
default to `nvme_single`/`true` for these hosts (no host-level override exists for them), so every
new conditional evaluates exactly as the old unconditional code did.

- [ ] **Step 8: Commit**

```bash
git add ansible/group_vars/storage.yml ansible/roles/storage/tasks/disk-nvme.yml ansible/roles/storage/tasks/main.yml
git commit -m "feat(storage): add disk-layout + meta-optional switches (node-10/11 behavior unchanged)"
```

### Task 2: mdadm RAID6 disk layout for JBOD nodes

**Files:**
- Create: `ansible/roles/storage/tasks/disk-mdadm-raid6.yml`
- Modify: `ansible/host_vars/eclipse.yml` (created in Task 3; referenced here)

**Why:** This is `eclipse`'s disk layout: 24 raw JBOD disks (JBOD mode already enabled manually
via the controller's ROM configuration utility — no Ansible step does this) become two RAID6
arrays of 12 disks each (11 members + 1 dedicated hot spare), mounted as two separate BeeGFS
storage targets. Uses `/dev/disk/by-id/wwn-*` paths, not `/dev/sdX` — SAS/SATA drive-letter
enumeration order isn't guaranteed stable across reboots or firmware updates, but the WWN-based
by-id symlink is.

**Interfaces:**
- Consumes: `beegfs_mdadm_arrays` (list of `{device, level, members, spares, mount, fs}`, defined
  per-host in `ansible/host_vars/eclipse.yml`, Task 3) and `beegfs_storage_targets` (Task 1's
  var, overridden per-host in Task 3 to match `beegfs_mdadm_arrays[*].mount`).

- [ ] **Step 1: Create `ansible/roles/storage/tasks/disk-mdadm-raid6.yml`**

```yaml
---
# ---- JBOD + mdadm RAID6 layout (mdadm_raid6) ----
# One BeeGFS storage target per array in beegfs_mdadm_arrays. Each array uses WWN-based
# /dev/disk/by-id paths (not /dev/sdX) so device-letter reshuffling across reboots can't corrupt
# the array membership.
- name: mdadm package present
  ansible.builtin.dnf:
    name: mdadm
    state: present

- name: Check whether each array already exists
  ansible.builtin.stat:
    path: "{{ item.device }}"
  loop: "{{ beegfs_mdadm_arrays }}"
  register: md_stat

- name: Create mdadm RAID6 arrays (idempotent — skipped if the device node already exists)
  ansible.builtin.command:
    cmd: >-
      mdadm --create {{ item.item.device }} --run --metadata=1.2
      --level={{ item.item.level }}
      --raid-devices={{ item.item.members | length }} {{ item.item.members | join(' ') }}
      --spare-devices={{ item.item.spares | length }} {{ item.item.spares | join(' ') }}
  loop: "{{ md_stat.results }}"
  when: not item.stat.exists
  register: md_create

- name: Wait for each array device node to appear
  ansible.builtin.wait_for:
    path: "{{ item.device }}"
    timeout: 60
  loop: "{{ beegfs_mdadm_arrays }}"

- name: Persist array assembly info to /etc/mdadm.conf (idempotent — one ARRAY line per array)
  ansible.builtin.shell: |
    set -euo pipefail
    LINE="$(mdadm --detail --scan {{ item.device }})"
    if grep -qF "$LINE" /etc/mdadm.conf 2>/dev/null; then
      echo "unchanged"
    else
      echo "$LINE" >> /etc/mdadm.conf
      echo "changed"
    fi
  args:
    executable: /bin/bash
  loop: "{{ beegfs_mdadm_arrays }}"
  register: mdadm_conf
  changed_when: mdadm_conf.stdout | trim == "changed"
```

Use exact equality, not substring `in`, for the `changed_when` check — `'changed' in
mdadm_conf.stdout` is a trap here because the string `"unchanged"` contains `"changed"` as a
substring (un-**changed**), so that comparison is `True` on both branches and the task would
report "changed" on every run regardless of whether a line was actually appended.

```yaml

- name: Filesystems on each array (non-destructive if already formatted)
  community.general.filesystem:
    dev: "{{ item.device }}"
    fstype: "{{ item.fs | default('xfs') }}"
  loop: "{{ beegfs_mdadm_arrays }}"

- name: Mounts for each array
  ansible.posix.mount:
    src: "{{ item.device }}"
    path: "{{ item.mount }}"
    fstype: "{{ item.fs | default('xfs') }}"
    opts: noatime
    state: mounted
  loop: "{{ beegfs_mdadm_arrays }}"

- name: mdmonitor enabled (email/log alert on future degraded-array events)
  ansible.builtin.systemd:
    name: mdmonitor
    enabled: true
    state: started
```

- [ ] **Step 2: Note the `--metadata=1.2` choice** — metadata is written 4KiB into the device
      (not at the very start), so a stray tool reading raw disk headers won't mistake a bare
      member disk for a filesystem. This is mdadm's current default on Rocky 9 but pinning it
      explicitly makes the array format an explicit, reviewable decision rather than "whatever the
      installed mdadm version defaults to."

- [ ] **Step 3: This task file cannot be verified standalone yet** — it depends on
      `beegfs_mdadm_arrays` (Task 3) and the real by-id device mapping (Task 8, live hardware —
      JBOD is already active, but which WWN corresponds to which bay still needs confirming on the
      real box). Verification happens in Task 9's GATE. Commit now so Task 1's
      `include_tasks: disk-mdadm-raid6.yml` resolves.

- [ ] **Step 4: Commit**

```bash
git add ansible/roles/storage/tasks/disk-mdadm-raid6.yml
git commit -m "feat(storage): mdadm RAID6 disk layout for JBOD bulk-storage nodes"
```

### Task 3: Inventory + host vars for eclipse

**Files:**
- Modify: `ansible/inventory/hosts.ini`
- Create: `ansible/host_vars/eclipse.yml`

**Why:** Registers the new node in the `[storage]` group and declares its disk layout. Cluster IP
and BMC IP are fixed, given values (see Global Constraints) — only the 10G NIC MAC is genuinely
unknown until Task 7 (live). The 24 by-id device paths are placeholder-free but **provisional** —
they assume disks enumerate as `sdb`..`sdy` in physical bay order, which Task 8 (live) must
verify against the real `/dev/disk/by-id` listing and correct if the actual enumeration differs.

- [ ] **Step 1: Add the node to `ansible/inventory/hosts.ini`** under `[storage]` (MAC is a
      placeholder-value `TBD-DISCOVER-IN-TASK-7` on purpose — Task 7 Step 2 discovers and
      overwrites it with the real 10G NIC MAC before any kickstart render happens; nothing reads
      this value until Task 7):

```ini
[storage]
kvm-node-10 ansible_host=192.168.5.29 storage_10g_mac=0c:c4:7a:78:a4:b7
kvm-node-11 ansible_host=192.168.5.30 storage_10g_mac=0c:c4:7a:7c:35:5d
eclipse ansible_host=192.168.5.160 storage_10g_mac=TBD-DISCOVER-IN-TASK-7
```

- [ ] **Step 2: Create `ansible/host_vars/eclipse.yml`**

```yaml
---
beegfs_disk_layout: mdadm_raid6
beegfs_run_meta: false

# 24 disks: 2× RAID6 arrays of 12 (11 members + 1 dedicated hot spare each).
# By-id paths assume physical-bay-order enumeration sdb..sdy — VERIFY against the real
# `/dev/disk/by-id` listing in Task 8 and correct this list if the real mapping differs.
beegfs_mdadm_arrays:
  - device: /dev/md0
    level: 6
    members:
      - /dev/disk/by-id/wwn-sdb-placeholder
      - /dev/disk/by-id/wwn-sdc-placeholder
      - /dev/disk/by-id/wwn-sdd-placeholder
      - /dev/disk/by-id/wwn-sde-placeholder
      - /dev/disk/by-id/wwn-sdf-placeholder
      - /dev/disk/by-id/wwn-sdg-placeholder
      - /dev/disk/by-id/wwn-sdh-placeholder
      - /dev/disk/by-id/wwn-sdi-placeholder
      - /dev/disk/by-id/wwn-sdj-placeholder
      - /dev/disk/by-id/wwn-sdk-placeholder
      - /dev/disk/by-id/wwn-sdl-placeholder
    spares:
      - /dev/disk/by-id/wwn-sdm-placeholder
    mount: /data/beegfs/storage-1
    fs: xfs
  - device: /dev/md1
    level: 6
    members:
      - /dev/disk/by-id/wwn-sdn-placeholder
      - /dev/disk/by-id/wwn-sdo-placeholder
      - /dev/disk/by-id/wwn-sdp-placeholder
      - /dev/disk/by-id/wwn-sdq-placeholder
      - /dev/disk/by-id/wwn-sdr-placeholder
      - /dev/disk/by-id/wwn-sds-placeholder
      - /dev/disk/by-id/wwn-sdt-placeholder
      - /dev/disk/by-id/wwn-sdu-placeholder
      - /dev/disk/by-id/wwn-sdv-placeholder
      - /dev/disk/by-id/wwn-sdw-placeholder
      - /dev/disk/by-id/wwn-sdx-placeholder
    spares:
      - /dev/disk/by-id/wwn-sdy-placeholder
    mount: /data/beegfs/storage-2
    fs: xfs

beegfs_storage_targets:
  - path: /data/beegfs/storage-1
    suffix: "01"
  - path: /data/beegfs/storage-2
    suffix: "02"
```

  The `wwn-sdX-placeholder` names are deliberately obviously-fake (not silently-plausible) so a
  converge run against real hardware fails loudly (`No such file`) rather than quietly doing the
  wrong thing, if Task 8's live edit is skipped by mistake.

  **Later correction (final whole-branch review):** this step's `[storage]` registration of
  `eclipse` — a hostname that does NOT follow the rest of the cluster's `kvm-node-N` numbering
  convention — turned out to hard-break the plan's own documented `add-storage.yml` invocation
  (Task 7 below). `ansible/playbooks/_confirm.yml`, the shared destructive-action guard imported
  by `add-storage.yml` (and `add-compute.yml`/`reprovision.yml`/`remove-compute.yml`/
  `remove-storage.yml`), originally required `node` to match `^kvm-node-[0-9]+$` outright,
  rejecting `eclipse` unconditionally. Fixed by broadening the guard's assert with an OR clause —
  a `kvm-node-N` name still matches the regex, OR the hostname is already a member of
  `groups['storage']`, which is exactly what this step's Step 1 registers:

```yaml
- name: Validate node name
  ansible.builtin.assert:
    that: >-
      (node | default('')) is match('^kvm-node-[0-9]+$')
      or (node | default('')) in (groups['storage'] | default([]))
    fail_msg: "Set -e node=kvm-node-N, or a registered [storage] hostname (got: '{{ node | default('') }}')."
    quiet: true
```

  Verified `ansible-playbook playbooks/_test-guard.yml -e node=eclipse -e confirm=yes` exits 0,
  and that the guard's pre-existing tests (`-e node=kvm-node-7 -e confirm=yes` passes,
  `-e node=bogus -e confirm=yes` fails) still hold. Added a durable regression case for the
  eclipse behavior to `scripts/test-lifecycle-playbooks.sh`.

- [ ] **Step 3: Commit**

```bash
git add ansible/inventory/hosts.ini ansible/host_vars/eclipse.yml
git commit -m "feat(inventory): register eclipse as a JBOD/mdadm bulk-storage node"
```

### Task 4: Disk-health monitoring (mdadm + SMART → Prometheus)

**Files:**
- Create: `ansible/roles/storage/templates/disk-health-metrics.sh.j2`
- Create: `ansible/roles/storage/tasks/disk-health.yml`
- Modify: `ansible/roles/storage/tasks/main.yml`

**Why:** `mdadm`/SMART health is local to this node — the existing BeeGFS textfile collector
(`ansible/roles/monitoring/tasks/beegfs_textfile.yml`) runs only on the head and queries BeeGFS's
own view of target reachability, which won't surface "array degraded, spare rebuilding" or a
predictive-failure SMART flag on an individual disk. `node_exporter` and its textfile-collector
directory are already installed cluster-wide by the `common` role (confirmed:
`ansible/roles/common/tasks/main.yml` installs `node_exporter` on `hosts: cluster`, which includes
`storage`), and Prometheus already scrapes every host in `groups['cluster']`
(`ansible/roles/monitoring/templates/prometheus.yml.j2` line 8) — so this task only needs to add a
collector script writing into the textfile dir; no Prometheus/head-side wiring is needed.

- [ ] **Step 1: Create `ansible/roles/storage/templates/disk-health-metrics.sh.j2`**

```bash
#!/usr/bin/env bash
# {{ ansible_managed }} — emit mdadm + SMART disk health as Prometheus textfile metrics.
set -uo pipefail
OUT="{{ node_exporter_textfile_dir }}/disk-health.prom"
TMP="${OUT}.$$"
: > "$TMP"
{
  echo '# HELP mdadm_array_degraded 1 if the array is degraded, else 0'
  echo '# TYPE mdadm_array_degraded gauge'
  echo '# HELP smart_predictive_failure 1 if SMART predicts imminent disk failure, else 0'
  echo '# TYPE smart_predictive_failure gauge'
} >> "$TMP"

for md in {{ beegfs_mdadm_arrays | map(attribute='device') | list | join(' ') }}; do
  name="$(basename "$md")"
  # Match "degraded" anywhere in the State line, not just the literal "clean, degraded" —
  # mdadm also reports "active, degraded" (dirty/degraded, not clean) and
  # "active, degraded, recovering"; a substring-only match on "clean, degraded" would silently
  # report those states as healthy.
  if timeout 10 mdadm --detail "$md" 2>/dev/null | grep -qE 'State :.*degraded'; then
    echo "mdadm_array_degraded{array=\"$name\"} 1" >> "$TMP"
  else
    echo "mdadm_array_degraded{array=\"$name\"} 0" >> "$TMP"
  fi
done

for n in $(seq 0 23); do
  dev=/dev/sda
  [ -b "$dev" ] || continue
  if timeout 10 smartctl -d "megaraid,$n" -H "$dev" 2>/dev/null | grep -qi 'FAILING_NOW\|Predictive Failure'; then
    echo "smart_predictive_failure{disk=\"$n\"} 1" >> "$TMP"
  else
    echo "smart_predictive_failure{disk=\"$n\"} 0" >> "$TMP"
  fi
done
mv -f "$TMP" "$OUT"
```

  Note the `smartctl -d megaraid,$n -H /dev/sda` syntax: even in JBOD mode, `megaraid_sas` still
  intercepts ATA passthrough, so plain `smartctl -a /dev/sdX` won't return useful SMART data —
  every physical disk behind this controller is queried through `/dev/sda` (any of the
  controller's exposed device nodes work as the ioctl target) with `-d megaraid,N` selecting the
  physical disk index `N`. This is a `smartmontools` feature — no vendor CLI tool required.

- [ ] **Step 2: Create `ansible/roles/storage/tasks/disk-health.yml`**

```yaml
---
- name: smartmontools present
  ansible.builtin.dnf:
    name: smartmontools
    state: present

- name: Disk-health metrics script
  ansible.builtin.template:
    src: disk-health-metrics.sh.j2
    dest: /usr/local/bin/disk-health-metrics.sh
    mode: "0755"

- name: Disk-health metrics oneshot service
  ansible.builtin.copy:
    dest: /etc/systemd/system/disk-health-metrics.service
    mode: "0644"
    content: |
      [Unit]
      Description=Write mdadm + SMART disk health to node_exporter textfile collector
      [Service]
      Type=oneshot
      ExecStart=/usr/local/bin/disk-health-metrics.sh

- name: Disk-health metrics timer (every 60s)
  ansible.builtin.copy:
    dest: /etc/systemd/system/disk-health-metrics.timer
    mode: "0644"
    content: |
      [Unit]
      Description=Run disk-health-metrics every 60s
      [Timer]
      OnBootSec=60
      OnUnitActiveSec=60
      [Install]
      WantedBy=timers.target

- name: Disk-health metrics timer enabled
  ansible.builtin.systemd:
    name: disk-health-metrics.timer
    daemon_reload: true
    enabled: true
    state: started
```

- [ ] **Step 3: Wire it into `main.yml`**, after the disk-layout includes:

```yaml
- name: Disk-health monitoring (mdadm_raid6 nodes only)
  ansible.builtin.include_tasks: disk-health.yml
  when: beegfs_disk_layout == "mdadm_raid6"
```

- [ ] **Step 4: Verify node-10/11 unaffected**

```bash
ansible-playbook site.yml --tags storage --limit kvm-node-10,kvm-node-11 --check --diff
```
GATE: `changed=0`.

- [ ] **Step 5: Commit**

```bash
git add ansible/roles/storage/templates/disk-health-metrics.sh.j2 ansible/roles/storage/tasks/disk-health.yml ansible/roles/storage/tasks/main.yml
git commit -m "feat(monitoring): mdadm + SMART disk health textfile collector for bulk-storage nodes"
```

### Task 5: Fix add-storage.yml addressing + BeeGFS storage pool + guarded buddy-mirror pairing

**Files:**
- Modify: `ansible/playbooks/add-storage.yml`

**Why:** Three fixes to the shared add-a-storage-node playbook, all required for `eclipse`
specifically: (1) its SSH-wait step computes the target IP by parsing digits out of the node name,
which throws on a non-numeric hostname like `eclipse`; (2) its final task unconditionally pairs
new targets into an automatic buddy-mirror group, which would incorrectly pair `eclipse`'s two
unmirrored targets with each other; (3) unmirrored bulk capacity needs a dedicated BeeGFS storage
pool so it's never used for default file placement.

- [ ] **Step 1: Fix the hostname-derived address computation.** Find:

```yaml
    - name: Wait for the storage node to answer SSH
      ansible.builtin.wait_for:
        host: "192.168.5.{{ 19 + (node.split('-')[-1] | int) }}"
        port: 22
        timeout: 1200
```

  Replace with (reads the address Ansible already has from inventory, for any hostname):

```yaml
    - name: Wait for the storage node to answer SSH
      ansible.builtin.wait_for:
        host: "{{ hostvars[node].ansible_host }}"
        port: 22
        timeout: 1200
```

  This is a strict improvement for the existing numbered nodes too — `hostvars['kvm-node-10'].
  ansible_host` resolves to `192.168.5.29`, the same value the old formula produced, so this is
  not a behavior change for them.

- [ ] **Step 2: Edit the header comment and add the `mirror_pair` var documentation** — find:

```yaml
---
# add-storage.yml — add a storage node to the BeeGFS tier (additive; no data migration).
# Kickstart step needs the WORKSTATION (BMC vmedia/PXE); BeeGFS steps run from the head.
#   1) Add the node to inventory/hosts.ini [storage] with storage_10g_mac=... and commit.
#   2) ansible-playbook playbooks/add-storage.yml -e node=kvm-node-NN -e confirm=yes
```

  Replace with:

```yaml
---
# add-storage.yml — add a storage node to the BeeGFS tier (additive; no data migration).
# Kickstart step needs the WORKSTATION (BMC vmedia/PXE); BeeGFS steps run from the head.
#   1) Add the node to inventory/hosts.ini [storage] with storage_10g_mac=... and commit.
#   2) ansible-playbook playbooks/add-storage.yml -e node=kvm-node-NN -e confirm=yes
#      -e mirror_pair=no    (default yes) — pass "no" for a node with NO matching buddy partner
#      (e.g. a lone bulk-capacity node): skips automatic buddy-group pairing and instead creates/
#      extends a separate "bulk" BeeGFS storage pool holding this node's unmirrored targets.
```

- [ ] **Step 3: Gate the existing auto-pair task.** Find:

```yaml
    - name: Pair new storage targets into a buddy group (automatic)
      ansible.builtin.command: >-
        beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage --force
      register: buddy
      changed_when: "'New buddy group' in buddy.stdout"
      failed_when: buddy.rc != 0 and 'already' not in buddy.stdout
```

  Replace with:

```yaml
    - name: Pair new storage targets into a buddy group (automatic)
      ansible.builtin.command: >-
        beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage --force
      register: buddy
      changed_when: "'New buddy group' in buddy.stdout"
      failed_when: buddy.rc != 0 and 'already' not in buddy.stdout
      when: (mirror_pair | default(true)) | bool

    - name: List this node's storage target IDs (for the bulk pool — unmirrored nodes only)
      ansible.builtin.command: beegfs-ctl --listtargets --nodetype=storage --state
      register: bulk_targets_probe
      changed_when: false
      when: not ((mirror_pair | default(true)) | bool)

    - name: Probe existing BeeGFS storage pools
      ansible.builtin.command: beegfs-ctl --liststoragepools
      register: pool_probe
      changed_when: false
      when: not ((mirror_pair | default(true)) | bool)

    - name: Create the "bulk" storage pool with this node's targets (first unmirrored node only)
      ansible.builtin.command: >-
        beegfs-ctl --addstoragepool --desc=bulk
        --targets={{ hostvars[node].beegfs_storage_targets | map(attribute='suffix')
          | map('regex_replace', '^', hostvars[node].beegfs_ids[node] | string) | join(',') }}
      when:
        - not ((mirror_pair | default(true)) | bool)
        - "'bulk' not in pool_probe.stdout"
      register: bulk_pool_create

    - name: Add this node's targets to the existing "bulk" pool (pool already exists)
      ansible.builtin.command: >-
        beegfs-ctl --modifystoragepool --poolid={{ pool_probe.stdout
          | regex_search('(\d+)\s+bulk', '\1') | first }}
        --addtargets={{ hostvars[node].beegfs_storage_targets | map(attribute='suffix')
          | map('regex_replace', '^', hostvars[node].beegfs_ids[node] | string) | join(',') }}
      when:
        - not ((mirror_pair | default(true)) | bool)
        - "'bulk' in pool_probe.stdout"

  A subtlety worth recording here: bare Jinja2 (`jinja2.Environment().from_string(...)`) parses
  `\1` inside a single-quoted string as a Python-style octal escape (`chr(1)`), which looks like it
  should break both the `regex_replace` backreference above and the `regex_search` group-selector
  below. But **Ansible's real templating pipeline does not behave like bare Jinja2 here** — verified
  directly by running both forms through `ansible-playbook` (`ansible.builtin.command: >-` with the
  exact same free-form syntax as these tasks): the original `beegfs_ids[node] ~ '\1'` backreference
  and the `regex_search('(\d+)\s+bulk', '\1')` group-selector BOTH produced the correct output
  (`--targets=301,302` and `--poolid=2`, respectively) under real Ansible execution, while the
  "corrected" double-backslash form (`'\\1'`) for `regex_search` actually *crashed* with
  `AttributeError: 'NoneType' object has no attribute 'group'`. Do not "fix" `'\1'` → `'\\1'` here —
  that is a regression, not a fix, despite what bare-Jinja2 testing suggests. The `regex_replace`
  line above is still written with the zero-width `^` anchor instead of a backreference — not
  because the backreference form was broken (it wasn't), but because it sidesteps this confusing,
  execution-context-dependent escaping quirk entirely for future readers. If touching this file
  again, verify any regex-backreference change via real `ansible-playbook` execution, not bare
  Jinja2 — the two do not agree on backslash-digit escape handling in this context.

  **Later correction (final whole-branch review):** the "Converge BeeGFS on the new storage node"
  play these two tasks live in is `hosts: head` (`kvm-node-12`) — but `beegfs_storage_targets` and
  `beegfs_ids` are `[storage]`-group-scoped vars (`ansible/group_vars/storage.yml` +
  `ansible/host_vars/eclipse.yml`), so on `kvm-node-12` itself (a `[head]` host) they're undefined.
  Confirmed via `ansible-inventory --host kvm-node-12`: neither var appears, while
  `--host eclipse` shows both. Fixed by reaching across to the target node's own vars via
  `hostvars[node].*` (the code above already reflects this) — the same pattern Step 1's SSH-wait
  fix established (`hostvars[node].ansible_host`). Verified with a standalone reproduction: the
  old unscoped form raised `'beegfs_storage_targets' is undefined` in a `hosts: head`-shaped play,
  while the `hostvars[node].`-prefixed form correctly resolved eclipse's real two targets,
  producing `--targets=301,302` and `--poolid=1` from the untouched `regex_search` line above.
  This also surfaced a separate, previously-undiscovered gap: `ansible/inventory/` had a
  `group_vars -> ../group_vars` symlink but no equivalent `host_vars -> ../host_vars` one, so
  `host_vars/eclipse.yml` never loaded for any playbook outside the `ansible/` root — silently
  falling back to the single-target group default instead of eclipse's real two-target list, even
  with the `hostvars[node].` fix in place. Added the missing `inventory/host_vars` symlink
  alongside the code fix.

    - name: Create the /mnt/beegfs/bulk directory, pointed at the bulk pool (idempotent)
      ansible.builtin.shell: |
        set -euo pipefail
        mkdir -p /mnt/beegfs/bulk
        POOLID="$(beegfs-ctl --liststoragepools | awk '/bulk/{print $1}')"
        beegfs-ctl --getentryinfo /mnt/beegfs/bulk | grep -q "Pool: $POOLID" || \
          beegfs-ctl --setpattern --pattern=raid0 --storagepoolid="$POOLID" /mnt/beegfs/bulk
      args:
        executable: /bin/bash
      when: not ((mirror_pair | default(true)) | bool)
```

  `beegfs-ctl --addstoragepool`/`--modifystoragepool`/`--liststoragepools` flag names are per the
  BeeGFS 7.4 admin guide's storage-pools feature — this repo has never used storage pools before,
  so **Task 9's GATE step re-verifies the exact flag spelling against `beegfs-ctl --help` on the
  real head node** before trusting this task in a live run; the pool/target/pattern *concept*
  (create pool → assign targets → setpattern with `--storagepoolid`) is what must survive even if
  a flag name needs a one-line fix.

- [ ] **Step 4: Commit**

```bash
git add ansible/playbooks/add-storage.yml
git commit -m "fix(beegfs): hostname-agnostic SSH wait + guard auto buddy-pairing + bulk storage pool"
```

### Task 6: Docs

**Files:**
- Modify: `docs/architecture.md`
- Modify: `inventory/nodes.md`

**Why:** Records the deliberate redundancy-model deviation so a future reader (including a future
you, months later) doesn't assume this node has the same node-level failure protection as
node-10/11.

- [ ] **Step 1: Add a line to `docs/architecture.md`** near the existing `s10`/`s11` node
      descriptions (around line 42-43):

```
    secl["<b>eclipse</b><br/>SC846 · 24×10TB SAS JBOD · mdadm RAID6 ×2<br/>beegfs-storage ONLY (no meta, no buddy mirror)<br/>Bulk pool — RAID6 protects single-disk failure; NO cross-node redundancy"]
```

- [ ] **Step 2: Add a row to `inventory/nodes.md`** for `eclipse` once physically confirmed
      (Task 7/8) — leave a one-line note in this task pointing at the table format already used
      for the other rows; the actual row is filled in with real `lsblk`/`lscpu` output during
      Task 10, not invented here.

- [ ] **Step 3: Commit**

```bash
git add docs/architecture.md
git commit -m "docs: document eclipse's bulk-storage pool redundancy model"
```

---

## Part B — Live execution runbook (operator-in-the-loop)

⛔ Everything below requires `eclipse` racked, cabled (10G data + IPMI), and reachable. Stop at
each GATE and confirm before continuing — several steps are destructive to `eclipse`'s own disks
(never to node-10/11 or existing cluster data).

> **Live-execution correction (2026-07-08):** the plan through Task 6 assumed a separate,
> dedicated small boot device distinct from the 24 bulk 10TB bays. On the real hardware, all 24
> bays (23× 10TB Seagate disks + 1× 476GB "AVAGO JBOD" boot volume) are exposed through the same
> JBOD controller as 24 generic block devices — there is no separate boot controller/bus. The
> first kickstart attempt landed the OS on `sda`, which the kernel happened to enumerate as one of
> the 23 bulk 10TB disks, not the intended 476GB boot volume (which enumerated as `sdx` on this
> boot — by-id WWN, not the `sdX` name, is what's actually stable). This required two fixes,
> applied live and carried back into the repo:
> - `provision/kickstart/storage-node.ks.j2` templates the boot-disk name via a new
>   `storage_boot_disk` variable (`default('sda')`, so kvm-node-10/11 are unaffected) instead of
>   hardcoding `sda` in every `ignoredisk`/`clearpart`/`bootloader`/`part --ondisk` line.
> - `ansible/host_vars/eclipse.yml` sets `storage_boot_disk: sdx` and — since the boot volume
>   permanently claims one of the 24 bays — `beegfs_mdadm_arrays` was redesigned for **23** disks,
>   not 24: an asymmetric split of 11 members + 1 spare (12 disks) and 10 members + 1 spare (11
>   disks), using the real by-id WWNs captured live from `/dev/disk/by-id` (all `0x5000c500...`
>   prefix for the 10TB disks; the boot volume's WWN, `0x600605b00bddacf0215690e604ccc0a7`, is
>   deliberately excluded from both arrays). Task 8/9's original "24 disks" language below reflects
>   the plan as originally written — treat this note as authoritative for the real disk count.
> Eclipse's OS was reinstalled after this fix, targeting `sdx` correctly.

### Task 7: Power on, discover the 10G MAC, kickstart-install Rocky 9

- [ ] **Step 1: Confirm `eclipse` is racked and cabled** (10G data NIC to the cluster fabric
      switch, IPMI to the management network) and that its BMC answers at the known address:
```bash
🔑 CREDENTIAL — read -rsp 'eclipse IPMI password: ' IPMI_PASSWORD; export IPMI_PASSWORD IPMI_USER=admin
ipmitool -I lanplus -H 192.168.40.234 -U "$IPMI_USER" -E chassis status | grep 'System Power'
```
GATE: command succeeds (node is currently off, so `System Power : off` is expected here — the
GATE is that the BMC *answers*, not the power state).

- [ ] **Step 2: Power on and capture the 10G NIC's MAC** — either read it off the UEFI PXE boot
      menu via IPMI SOL/iKVM, or boot any rescue/live media once and run
      `ip -o link show | grep -v lo`:
```bash
ipmitool -I lanplus -H 192.168.40.234 -U "$IPMI_USER" -E chassis power on
```

- [ ] **Step 3: Add a DHCP reservation for the discovered MAC → `192.168.5.160`** on the cluster
      gateway, using the same mechanism already in place for kvm-node-10/11's `.5` reservations
      (per the cluster's DHCP-addressing setup — this reservation lives on the gateway device,
      outside this repo's Ansible management). `ansible_host=192.168.5.160` in `hosts.ini` only
      resolves correctly once this reservation exists.

- [ ] **Step 4: Update `ansible/inventory/hosts.ini` with the real MAC** (replacing the
      `TBD-DISCOVER-IN-TASK-7` placeholder from Task 3):
```bash
sed -i 's/storage_10g_mac=TBD-DISCOVER-IN-TASK-7/storage_10g_mac=<REAL_MAC_HERE>/' ansible/inventory/hosts.ini
git add ansible/inventory/hosts.ini
git commit -m "chore(inventory): set eclipse's real 10G MAC"
```

- [ ] **Step 5: Kickstart-install Rocky 9 on the boot device** using the existing flow (the
      kickstart template needs no changes — it only ever touches `sda`, and the 24
      RAID-controller disks stay separate regardless of their JBOD state):
```bash
ansible-playbook playbooks/add-storage.yml -e node=eclipse -e confirm=yes -e mirror_pair=no
```
This pauses at the "kickstart the node now" reminder — PXE/vmedia-boot `eclipse` from the
workstation using its rendered kickstart (same as node-10/11's original install), then let the
play continue once it answers SSH.

GATE: playbook reaches "Wait for the storage node to answer SSH" and succeeds (confirms Task 5
Step 1's `hostvars[node].ansible_host` fix works), then proceeds into the storage-role converge
(which will fail at the mdadm step — expected, continue to Task 8 first).

### Task 8: Verify JBOD device mapping, correct host_vars

- [ ] **Step 1: SSH to `eclipse` and confirm the 24 JBOD disks are visible** (proof the
      already-configured controller ROM setting is in effect) **and capture the real by-id
      mapping**:
```bash
ssh eclipse 'lsblk -d -o NAME,SIZE,MODEL'
ssh eclipse 'ls -la /dev/disk/by-id/ | grep wwn | grep -v part'
```
GATE: `lsblk` shows 24 disks beyond the boot device, each ~9.1TiB (10TB); the by-id listing shows
24 `wwn-*` entries (one per physical disk, no partition suffixes). If fewer than 24 appear, JBOD
mode did not take effect on every disk — stop and recheck the controller ROM configuration before
continuing (do not proceed to Task 9 with a partial disk set).

- [ ] **Step 2: Correct `ansible/host_vars/eclipse.yml`** — replace every
      `wwn-sdX-placeholder` value with the real `wwn-...` strings from Step 1's `ls` output,
      preserving the same array/spare grouping (11 members + 1 spare per array, 2 arrays). Commit:
```bash
git add ansible/host_vars/eclipse.yml
git commit -m "chore(storage): eclipse real by-id disk mapping"
```

### Task 9: Converge — create arrays, BeeGFS storage targets, bulk pool

- [ ] **Step 1: Verify the BeeGFS storage-pool CLI flags** (Task 5's caveat) before trusting the
      pool-creation task:
```bash
ssh head 'beegfs-ctl --help 2>&1 | grep -A3 -i storagepool'
```
If `--addstoragepool`/`--modifystoragepool`/`--liststoragepools` differ from what
`playbooks/add-storage.yml` (Task 5) uses, fix that task file now, commit, and continue.

- [ ] **Step 2: Full converge**
```bash
ansible-playbook playbooks/add-storage.yml -e node=eclipse -e confirm=yes -e mirror_pair=no
```

- [ ] **Step 3: Verify mdadm arrays are healthy**
```bash
ssh eclipse 'cat /proc/mdstat; mdadm --detail /dev/md0 /dev/md1 | grep -E "State|Active Devices|Spare"'
```
GATE: both arrays `State : clean`, `Active Devices : 11`, `Spare Devices : 1`, no `degraded`.

- [ ] **Step 4: Verify BeeGFS storage targets registered, storage-only (no meta)**
```bash
ssh head 'beegfs-ctl --listtargets --nodetype=storage --state; beegfs-ctl --listnodes --nodetype=meta'
```
GATE: targets `301` and `302` listed `Online`/`Good`; the meta node list still shows only 2
entries (kvm-node-10, kvm-node-11) — `eclipse` must NOT appear as a meta node.

- [ ] **Step 5: Verify the bulk pool and directory**
```bash
ssh head 'beegfs-ctl --liststoragepools; beegfs-ctl --getentryinfo /mnt/beegfs/bulk'
```
GATE: a `bulk` pool listed containing targets 301/302; `/mnt/beegfs/bulk`'s entry info shows that
pool ID, not the default pool.

- [ ] **Step 6: End-to-end write test into the bulk pool**
```bash
ssh head 'dd if=/dev/urandom of=/mnt/beegfs/bulk/testfile bs=1M count=1024 status=progress && beegfs-ctl --getentryinfo /mnt/beegfs/bulk/testfile'
```
GATE: write succeeds; `--getentryinfo` shows the file striped across targets 301/302 (RAID0
pattern within the bulk pool), not the mirrored 101/201 targets. Delete the test file after:
`ssh head 'rm /mnt/beegfs/bulk/testfile'`.

### Task 10: Confirm monitoring

- [ ] **Step 1: Re-render Prometheus config on the head** (picks up `eclipse` automatically —
      it's now in `groups['cluster']` via `[storage]`):
```bash
ansible-playbook site.yml --tags monitoring --limit head
```

- [ ] **Step 2: Verify Prometheus is scraping the new node and the disk-health metrics exist**
```bash
curl -s http://192.168.5.31:9090/api/v1/targets | grep -o '"192.168.5.160:9100"'
ssh eclipse 'cat /var/lib/node_exporter/textfile_collector/disk-health.prom'
```
GATE: target present and `up`; `disk-health.prom` shows `mdadm_array_degraded{array="md0"} 0` and
`{array="md1"} 0`, plus `smart_predictive_failure{...} 0` lines for the 24 disks.

- [ ] **Step 3: Finish `inventory/nodes.md`'s `eclipse` row** (deferred from Task 6 Step 2, now
      that real hardware facts exist):
```bash
ssh eclipse 'lscpu | grep -E "Model name|Socket|Core|Thread"; free -g; lsblk -d -o NAME,SIZE,MODEL'
```
Fill in the row matching the existing table's column format, commit.

### Task 11: Wrap up

- [ ] **Step 1: Full idempotency re-run across all three storage nodes**
```bash
ansible-playbook site.yml --tags storage --limit kvm-node-10,kvm-node-11,eclipse --check --diff
```
GATE: `changed=0` across all three.

- [ ] **Step 2: Open a PR per `superpowers:finishing-a-development-branch`** — do not merge to
      `main` directly (Global Constraints / branch discipline).
