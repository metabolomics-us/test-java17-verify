# Cluster-wide DHCP Addressing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every cluster node gets its `192.168.5.0/24` ("`.5`") address via DHCP (static reservations on the `.1` router preserve the identical map); only the head's campus/public address stays static; `vim-enhanced` is present on every node.

**Architecture:** Node-side config only. Head + storage flip to DHCP declaratively via `nmstate`; compute flips via a DHCP Warewulf network overlay. Kickstarts updated for reinstall coherence. `vim-enhanced` added to the compute image (already present on head/storage via the `common` role). The `.1` reservation map is a user-owned precondition.

**Tech Stack:** Ansible, nmstate (declarative networking), Warewulf 4.7 (OpenHPC) overlays, Anaconda kickstart, bash test scripts (`grep -qE` over `DRY_RUN`/rendered output), `jinja2` (Python, for template-render tests).

**Spec:** `docs/superpowers/specs/2026-06-22-cluster-dhcp-addressing-design.md`

**HARD PRECONDITION (user-owned):** Before applying (Task 6), the `192.168.5.1` DHCP server must have static reservations pinning the identical current map — head `ens1f1` MAC → `.31`, `storage_10g_mac` → `.29/.30`, each compute PXE MAC → `192.168.5.(19+N)`. A missing/wrong reservation = that node gets no pinned IP and `head_ip`-bound services / BeeGFS / Slurm break.

---

## File Structure

- `scripts/test-network-config.sh` — **new** offline test: renders the nmstate templates + storage kickstart with sample vars and asserts DHCP/static structure. Mirrors the `check`/`check_not` idiom of `test-ww-*.sh`.
- `ansible/roles/head/templates/head-nmstate.yml.j2` — head cluster NIC → DHCP (campus stays static).
- `provision/nmstate/head-kvm-node-12.yml` — committed reference, kept in lockstep with the template.
- `provision/kickstart/head-kvm-node-12.ks` — head install-time network → DHCP on the cluster NIC (campus static).
- `ansible/roles/storage/templates/storage-nmstate.yml.j2` — **new** storage desired-state (single `.5` NIC → DHCP, accepts `.1` gw+DNS).
- `ansible/roles/storage/tasks/main.yml` — install nmstate, resolve NIC name from MAC, render + apply (added at top).
- `ansible/site.yml` — storage play gets `serial: 1`.
- `provision/kickstart/storage-node.ks.j2` + `provision/kickstart/rendered/*.ks` — install-time network → `--bootproto=dhcp`.
- `scripts/ww-build-image.sh` — add `vim-enhanced` to the image package list.
- `scripts/test-ww-build-image.sh` — assert `vim-enhanced` is installed.
- `provision/warewulf/overlays/` — **new** repo-tracked DHCP network overlay file for compute, + deploy notes.

---

## Task 1: Head cluster NIC → DHCP (nmstate template + reference + kickstart)

**Files:**
- Create: `scripts/test-network-config.sh`
- Modify: `ansible/roles/head/templates/head-nmstate.yml.j2`
- Modify: `provision/nmstate/head-kvm-node-12.yml`
- Modify: `provision/kickstart/head-kvm-node-12.ks`

- [ ] **Step 1: Write the failing test**

> **As committed:** the helpers use POSIX **`grep -qE`** with **flat single-line** assertions (stock Rocky 9 `grep` lacks `-P`), and `render()` uses `jinja2.Environment(undefined=jinja2.StrictUndefined)`. The `grep -qPz`/multiline block below is the original draft — prefer the committed `grep -qE` form (see `scripts/test-network-config.sh` on the branch).

Create `scripts/test-network-config.sh`:

```bash
#!/usr/bin/env bash
#
# test-network-config.sh — offline render tests for the cluster DHCP addressing
# change. Renders the nmstate templates + storage kickstart with sample vars
# (jinja2) and asserts: head cluster NIC = DHCP with auto-* off (campus owns the
# default route + DNS), head campus NIC = static public, storage NIC = DHCP.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
# -P -z: PCRE over the whole file as one record, so '\n' and ' +' match across
# lines (plain -E treats '\n' as a literal 'n'). Single-line patterns work too.
check(){ if grep -qPz -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qPz -- "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' should be absent in $3"; fail=1
  else echo "  ok: $1"; fi; }

# Render a jinja2 template ($1) to stdout with the sample-var dict baked below.
render(){ python3 - "$1" <<'PY'
import sys, jinja2
v = dict(
    ansible_managed="ansible-managed",
    head_cluster_nic="ens1f1", head_campus_nic="ens1f0",
    head_ip="192.168.5.31", cluster_prefix=24,
    head_public_ip="128.120.143.172", head_public_prefix=24,
    head_public_gateway="128.120.143.1",
    head_public_dns=["128.120.136.129", "128.120.136.133"],
    head_public_search="server.fiehnlab.ucdavis.edu",
    head_disabled_nics=["eno1", "eno2"],
    storage_nic="eno4", cluster_gateway="192.168.5.1",
    inventory_hostname="kvm-node-10",
)
src = open(sys.argv[1]).read()
print(jinja2.Template(src).render(**v))
PY
}

render "$ROOT/ansible/roles/head/templates/head-nmstate.yml.j2" > "$TMP/head.yml"

# Cluster NIC (ens1f1): DHCP on, and NONE of the .1 lease's gw/dns/routes accepted.
check "head cluster NIC is DHCP" \
  'name: ens1f1\n +type: ethernet\n +state: up\n +ipv4:\n +enabled: true\n +dhcp: true' "$TMP/head.yml"
check "head cluster NIC rejects lease DNS"     'auto-dns: false' "$TMP/head.yml"
check "head cluster NIC rejects lease gateway" 'auto-gateway: false' "$TMP/head.yml"
check "head cluster NIC rejects lease routes"  'auto-routes: false' "$TMP/head.yml"
# Campus NIC (ens1f0): unchanged static public IP.
check "head campus NIC stays static" \
  'name: ens1f0\n(.|\n)*dhcp: false\n +address:\n +- ip: 128.120.143.172' "$TMP/head.yml"
# Campus still owns the default route + DNS.
check "default route via campus" 'next-hop-interface: ens1f0' "$TMP/head.yml"
check_not "no static .31 left on the cluster NIC" 'ip: 192.168.5.31' "$TMP/head.yml"

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

Make it executable: `chmod +x scripts/test-network-config.sh`

- [ ] **Step 2: Run test to verify it fails**

Run: `./scripts/test-network-config.sh`
Expected: FAIL — `head cluster NIC is DHCP` (template still has `dhcp: false` + static `ip: 192.168.5.31`) and `no static .31 left on the cluster NIC`.

- [ ] **Step 3: Edit the head nmstate template**

In `ansible/roles/head/templates/head-nmstate.yml.j2`, replace the cluster-NIC block (the `- name: {{ head_cluster_nic }}` interface, currently `dhcp: false` with a static `head_ip` address) with:

```jinja
  - name: {{ head_cluster_nic }}
    type: ethernet
    state: up
    ipv4:
      enabled: true
      dhcp: true
      auto-dns: false       # campus ({{ head_campus_nic }}) owns DNS — see dns-resolver above
      auto-gateway: false   # campus owns the default route
      auto-routes: false    # ignore any routes the {{ cluster_gateway }} lease offers
    ipv6:
      enabled: false
```

Leave the `dns-resolver` block, the campus default route, the campus NIC block, and the disabled-NIC loop untouched.

- [ ] **Step 4: Run test to verify it passes**

Run: `./scripts/test-network-config.sh`
Expected: PASS (`ALL PASS`).

- [ ] **Step 5: Mirror the edit into the committed reference**

Edit `provision/nmstate/head-kvm-node-12.yml` — the cluster NIC (`ens1f1`, line ~38-41 has `dhcp: false` + `address: [{ip: 192.168.5.31, prefix-length: 24}]`). Replace its `ipv4:` block with:

```yaml
    ipv4:
      enabled: true
      dhcp: true
      auto-dns: false
      auto-gateway: false
      auto-routes: false
```

(This file is the human-readable reference; it must match what the template renders. The campus `ens1f0` static block stays.)

- [ ] **Step 6: Update the head kickstart (reinstall coherence)**

In `provision/kickstart/head-kvm-node-12.ks`:
- Line 14, the `network --device=...` for the cluster NIC: change `--bootproto=static --ip=192.168.5.31 --netmask=255.255.255.0 --gateway=192.168.5.1 --nameserver=192.168.5.1` → `--bootproto=dhcp` (keep `--device`, `--hostname`, `--onboot=yes`). Leave the campus NIC line static.
- Line ~88, the embedded nmstate block for the cluster NIC: change `ipv4: {enabled: true, dhcp: false, address: [{ip: 192.168.5.31, prefix-length: 24}]}` → `ipv4: {enabled: true, dhcp: true, auto-dns: false, auto-gateway: false, auto-routes: false}`. Leave the campus line (`128.120.143.172`) static.

- [ ] **Step 7: Commit**

```bash
git add scripts/test-network-config.sh \
  ansible/roles/head/templates/head-nmstate.yml.j2 \
  provision/nmstate/head-kvm-node-12.yml \
  provision/kickstart/head-kvm-node-12.ks
git commit -m "feat(network): head cluster NIC via DHCP, campus stays static

Cluster NIC ens1f1 -> dhcp with auto-dns/gateway/routes=false so the .1 lease
cannot steal the campus default route or DNS. head_ip (.31) is pinned by a .1
reservation. Campus ens1f0 keeps its static public IP. Reference + kickstart
kept in lockstep. New scripts/test-network-config.sh renders + asserts this.

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

## Task 2: Storage NICs → DHCP (new nmstate in storage role + kickstart + serial)

**Files:**
- Create: `ansible/roles/storage/templates/storage-nmstate.yml.j2`
- Modify: `ansible/roles/storage/tasks/main.yml` (add network block at top)
- Modify: `ansible/site.yml` (storage play `serial: 1`)
- Modify: `provision/kickstart/storage-node.ks.j2`
- Modify: `scripts/test-network-config.sh` (extend)
- Re-render: `provision/kickstart/rendered/*.ks`

- [ ] **Step 1: Extend the test (failing)**

Append to `scripts/test-network-config.sh`, just before the final `[ $fail -eq 0 ]` line. Use the **flat single-line `grep -qE`** idiom established in Task 1 (no multiline `\n` patterns — stock Rocky 9 grep lacks `-P`):

```bash
# ---- storage nmstate: single .5 NIC via DHCP, ACCEPTS the .1 gw + DNS ----
render "$ROOT/ansible/roles/storage/templates/storage-nmstate.yml.j2" > "$TMP/stor.yml"
check "storage NIC name rendered"     'name: eno4' "$TMP/stor.yml"
check "storage NIC is DHCP"           'dhcp: true' "$TMP/stor.yml"
check "storage accepts lease DNS"     'auto-dns: true' "$TMP/stor.yml"
check "storage accepts lease gateway" 'auto-gateway: true' "$TMP/stor.yml"
check "storage accepts lease routes"  'auto-routes: true' "$TMP/stor.yml"

# ---- storage kickstart: install-time DHCP, no static IP ----
render "$ROOT/provision/kickstart/storage-node.ks.j2" > "$TMP/stor.ks"
check "storage kickstart uses DHCP" 'network --device=.*--bootproto=dhcp' "$TMP/stor.ks"
check_not "storage kickstart has no static --ip" 'bootproto=dhcp.*--ip=' "$TMP/stor.ks"
```

Note: the `render()` sample dict already defines `storage_nic="eno4"`, `cluster_gateway`, `inventory_hostname`. Because the render now uses `jinja2.StrictUndefined`, every variable the storage kickstart *accesses* must be supplied. After the DHCP edit the kickstart still references `ansible_host` (header comment), `root_ssh_pubkeys`, `bios_boot`, `storage_10g_mac`, and `inventory_hostname` (it no longer uses `cluster_dns`/`cluster_gateway` on the network line). Add the missing ones to the `render()` dict in the `PY` heredoc:

```python
    ansible_host="192.168.5.29", bios_boot=True,
    root_ssh_pubkeys=["ssh-ed25519 AAAA test"],
    storage_10g_mac="0c:c4:7a:78:a4:b7",
```

- [ ] **Step 2: Run test to verify it fails**

Run: `./scripts/test-network-config.sh`
Expected: FAIL — `storage-nmstate.yml.j2` does not exist yet (jinja2 raises, render empty) and the kickstart still says `--bootproto=static`.

- [ ] **Step 3: Create the storage nmstate template**

Create `ansible/roles/storage/templates/storage-nmstate.yml.j2`:

```jinja
# {{ ansible_managed }}
# Declarative storage-node network (nmstate). The single 10G fabric NIC takes its
# .5 address via DHCP (static reservation on {{ cluster_gateway }}). Unlike the head,
# a storage node SHOULD accept the .1 gateway + DNS — they equal cluster_gateway /
# cluster_dns. Rendered + applied by roles/storage/tasks/main.yml.
---
interfaces:
  - name: {{ storage_nic }}
    type: ethernet
    state: up
    ipv4:
      enabled: true
      dhcp: true
      auto-dns: true
      auto-gateway: true
      auto-routes: true
    ipv6:
      enabled: false
```

- [ ] **Step 4: Switch the storage kickstart to DHCP**

In `provision/kickstart/storage-node.ks.j2`, line 13, replace:

```jinja
network --device={{ storage_10g_mac }} --bootproto=static --ip={{ ansible_host }} --netmask=255.255.255.0 --gateway={{ cluster_gateway }} --nameserver={{ cluster_dns | join(',') }} --hostname={{ inventory_hostname }} --onboot=yes
```

with:

```jinja
network --device={{ storage_10g_mac }} --bootproto=dhcp --hostname={{ inventory_hostname }} --onboot=yes
```

- [ ] **Step 5: Run test to verify it passes**

Run: `./scripts/test-network-config.sh`
Expected: PASS (`ALL PASS`).

- [ ] **Step 6: Add the network block to the storage role (resolve NIC name from MAC, render, apply)**

In `ansible/roles/storage/tasks/main.yml`, insert at the very top (before `Chrony client`):

```yaml
# ---- .5 fabric address via DHCP (static reservation on cluster_gateway) ----
# Declarative nmstate, like the head. Applied early so the NIC reacquires its
# pinned IP before the rest of the play. nmstatectl carries checkpoint/rollback;
# combined with the serial:1 storage play this can't drop both storage nodes at
# once. The IP is unchanged (reservation), so the SSH control path survives.
- name: nmstate present
  ansible.builtin.dnf:
    name: nmstate
    state: present

- name: Resolve the storage NIC device name from storage_10g_mac
  ansible.builtin.set_fact:
    storage_nic: "{{ ansible_facts.interfaces
      | map('extract', ansible_facts)
      | selectattr('macaddress', 'defined')
      | selectattr('macaddress', 'equalto', storage_10g_mac | lower)
      | map(attribute='device') | first }}"

- name: Render storage network desired-state
  ansible.builtin.template:
    src: storage-nmstate.yml.j2
    dest: /etc/nmstate/storage.yml
    mode: "0644"

- name: Apply storage network state (declarative, checkpoint-rollback)
  ansible.builtin.command: nmstatectl apply /etc/nmstate/storage.yml
  # nmstatectl apply always exits 0 and is a no-op when state already matches;
  # report not-changed to keep --check honest (same rationale as the head role).
  changed_when: false
```

- [ ] **Step 7: Make the storage play serial**

In `ansible/site.yml`, the `Storage nodes (BeeGFS meta + storage)` play, add `serial: 1` under the play name:

```yaml
- name: Storage nodes (BeeGFS meta + storage)
  hosts: storage
  serial: 1
  roles:
    - storage
```

- [ ] **Step 8: Re-render the storage kickstarts**

> **Note (discovered during implementation):** `provision/kickstart/rendered/` is **gitignored** — those files are NOT tracked, so they are never committed. `render-kickstarts.yml` writes the head's serving dir (`/srv/provision/ks/*.ks`), not `rendered/`. So re-rendering is a **head-side** step run after merge, not a repo change.

Run on the head after merge:

```bash
ansible-playbook ansible/render-kickstarts.yml
grep -n 'network --device' /srv/provision/ks/*.ks   # each: --bootproto=dhcp, no --ip=
```

Expected: each storage kickstart's `network` line reads `--bootproto=dhcp` with no `--ip=`.

- [ ] **Step 9: Commit**

```bash
# NOTE: provision/kickstart/rendered/*.ks is gitignored — do NOT git add it.
git add ansible/roles/storage/templates/storage-nmstate.yml.j2 \
  ansible/roles/storage/tasks/main.yml ansible/site.yml \
  provision/kickstart/storage-node.ks.j2 \
  scripts/test-network-config.sh
git commit -m "feat(network): storage nodes get .5 via DHCP (live + reinstall)

New storage nmstate desired-state flips the single 10G NIC to DHCP (accepting
the .1 gateway + DNS); NIC name resolved from storage_10g_mac via facts. Storage
play is serial:1 so a slip can't drop both nodes (and the BeeGFS tier) at once.
Kickstart + rendered installs switched to --bootproto=dhcp. Test extended.

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

## Task 3: `vim-enhanced` in the compute image

**Files:**
- Modify: `scripts/ww-build-image.sh` (package list)
- Modify: `scripts/test-ww-build-image.sh` (assert it)

- [ ] **Step 1: Add the failing assertion**

In `scripts/test-ww-build-image.sh`, after the `check "installs apptainer"` line (~29), add:

```bash
check "installs vim-enhanced"                'vim-enhanced' "$OUT"
```

- [ ] **Step 2: Run test to verify it fails**

Run: `./scripts/test-ww-build-image.sh`
Expected: FAIL — `installs vim-enhanced — pattern 'vim-enhanced' not found`.

- [ ] **Step 3: Add the package**

In `scripts/ww-build-image.sh`, the `dnf --installroot=...` install list (step 2, ends `... kernel-devel gcc make ignition`), add `vim-enhanced`:

```bash
run dnf --installroot="$CHROOT" --setopt=reposdir=/etc/yum.repos.d --releasever=9 -y install \
  kernel ohpc-base-compute slurm-slurmd-ohpc hwloc-libs munge lmod-ohpc chrony \
  apptainer beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make ignition \
  vim-enhanced
```

- [ ] **Step 4: Run test to verify it passes**

Run: `./scripts/test-ww-build-image.sh`
Expected: PASS (`ALL PASS`).

- [ ] **Step 5: Commit**

```bash
git add scripts/ww-build-image.sh scripts/test-ww-build-image.sh
git commit -m "feat(image): add vim-enhanced to the compute image

Head + storage already get vim-enhanced via the common role; compute nodes are
not in the Ansible inventory, so it must be baked into the Warewulf image. Test
asserts it is installed.

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

## Task 4: Compute `.5` address via DHCP (Warewulf network overlay)

Warewulf bakes a static NIC into the wwinit network overlay from each node's
registered `--ipaddr`. We override that template so the primary netdev renders
DHCP (`method=auto`). warewulfd still identifies nodes by MAC at PXE, so the
runtime IP no longer needs to be static. This task runs **on the head**.

**Files:**
- Create: `provision/warewulf/overlays/<captured-network-template>` (repo copy, version-controlled)
- (deploy step writes onto the head's live wwinit overlay)

- [ ] **Step 1: Discover the stock network template on the head**

Run (on the head):

```bash
grep -rlE 'method=manual|BOOTPROTO|NetDevs|\.Ipaddr' \
  /var/lib/warewulf/overlays /usr/share/warewulf/overlays 2>/dev/null
```

Expected: one or more `*.ww` template paths — typically the wwinit NetworkManager keyfile, e.g.
`/var/lib/warewulf/overlays/wwinit/rootfs/etc/NetworkManager/system-connections/ww4-managed.nmconnection.ww`.
Record the exact path as `$TPL`. Inspect it: `cat "$TPL"` — confirm it iterates `.ThisNode.NetDevs` and emits `[ipv4]` with `method=manual` + `address1=`.

- [ ] **Step 2: Capture the stock template into the repo**

```bash
mkdir -p provision/warewulf/overlays/wwinit/rootfs/etc/NetworkManager/system-connections
cp "$TPL" provision/warewulf/overlays/wwinit/rootfs/etc/NetworkManager/system-connections/$(basename "$TPL").orig
```

This `.orig` copy is the pristine reference (so the DHCP edit is reviewable as a diff and re-derivable after a Warewulf package upgrade).

- [ ] **Step 3: Produce the DHCP variant**

Copy the `.orig` to the deployable name (drop `.orig`) and change the `[ipv4]` section so it renders DHCP: replace the `method=manual` line with `method=auto` and delete the `address1=`/`gateway=`/`dns=`/`may-fail=` manual lines inside the per-netdev `[ipv4]` block. The resulting `[ipv4]` block must read exactly:

```
[ipv4]
method=auto
```

Keep everything else (the `[connection]` id/interface-name templating over `.ThisNode.NetDevs`, the `[ipv6] method=disabled`/`method=link-local` line, and the surrounding Go-template `range`) **identical** to `.orig` — only the `[ipv4]` method/address lines change. Save as:
`provision/warewulf/overlays/wwinit/rootfs/etc/NetworkManager/system-connections/$(basename "$TPL")`.

- [ ] **Step 4: Add a render assertion to the network test**

Append to `scripts/test-network-config.sh` before the final `[ $fail -eq 0 ]`:

```bash
# ---- compute DHCP overlay: ipv4 renders DHCP, no baked static address ----
WWNET=$(ls "$ROOT"/provision/warewulf/overlays/wwinit/rootfs/etc/NetworkManager/system-connections/*.nmconnection.ww 2>/dev/null | grep -v '\.orig$' | head -1)
if [ -n "$WWNET" ]; then
  check "compute overlay ipv4 is DHCP" 'method=auto' "$WWNET"
  check_not "compute overlay has no static address" 'address1=' "$WWNET"
else
  echo "  FAIL: compute DHCP overlay template not found"; fail=1
fi
```

Run: `./scripts/test-network-config.sh`
Expected: PASS (`ALL PASS`) once Step 3's file exists.

- [ ] **Step 5: Deploy the DHCP template onto the head's wwinit overlay + rebuild**

```bash
cp provision/warewulf/overlays/wwinit/rootfs/etc/NetworkManager/system-connections/$(basename "$TPL") "$TPL"
wwctl overlay build
```

Expected: `wwctl overlay build` completes without error.

- [ ] **Step 6: Canary one node, then verify**

Reboot **node-9** only (the proven canary) so it re-provisions and re-applies the overlay:

```bash
wwctl power cycle kvm-node-9   # or IPMI; node-9 BMC per memory
```

After it boots, from the head:

```bash
ssh kvm-node-9 'nmcli -t -f IP4.ADDRESS,GENERAL.STATE device show | grep 192.168.5.28; \
  nmcli -t -f ipv4.method connection show --active'
```

Expected: node-9 holds `192.168.5.28/24` and the active cluster connection's `ipv4.method` is `auto` (DHCP). `slurmd` IDLE and `/mnt/beegfs` mounted (full smoke in Task 6).

- [ ] **Step 7: Commit**

```bash
git add provision/warewulf/overlays scripts/test-network-config.sh
git commit -m "feat(network): compute nodes get .5 via DHCP (Warewulf overlay)

Override the wwinit network template so the node NIC renders ipv4 method=auto
instead of the baked static --ipaddr. warewulfd still IDs nodes by MAC at PXE.
Pristine stock template kept as .orig for diff/re-derivation. Test asserts the
overlay renders DHCP with no static address. Canary node-9 verified.

Co-Authored-By: Claude Opus 4.8 (1M context) <noreply@anthropic.com>"
```

---

## Task 5: Full test pass + idempotence

**Files:** none (verification only)

- [ ] **Step 1: Run all offline tests**

```bash
./scripts/test-network-config.sh
./scripts/test-ww-build-image.sh
./scripts/test-ww-register-nodes.sh
```

Expected: `test-network-config.sh` and `test-ww-build-image.sh` print `ALL PASS`.
**Known pre-existing failure (NOT from this branch):** `test-ww-register-nodes.sh` fails one check (`G7 scratch at /localscratch` — a stale `/localscratch$` end-anchor that doesn't account for the `--fswipe` flag added earlier). It fails identically at the branch point `a14c241`. Out of scope here; fix separately.

- [ ] **Step 2: Ansible dry-run (syntax + no surprises)**

```bash
ansible-playbook ansible/site.yml --syntax-check
```

Expected: no errors. (A full `--check` against live hosts is part of Task 6.)

---

## Task 6: Apply to the live cluster + smoke (on the head)

**Files:** none (deployment + verification). Do NOT start until the `.1` reservations precondition is satisfied.

- [ ] **Step 1: Confirm reservations exist**

Confirm with the operator that `.1` has reservations for the head `ens1f1` MAC (→`.31`), both `storage_10g_mac` (→`.29/.30`), and every compute PXE MAC (→`.(19+N)`). Do not proceed otherwise.

- [ ] **Step 2: Apply head + storage**

```bash
ansible-playbook ansible/site.yml
```

Expected: head `network.yml` applies the DHCP cluster NIC; storage role applies its nmstate one node at a time (`serial: 1`). Playbook completes; no host goes unreachable.

- [ ] **Step 3: Verify the head**

```bash
nmcli -t -f ipv4.method connection show --active        # cluster conn => auto
ip -4 addr show ens1f1 | grep 192.168.5.31              # DHCP-assigned .31
ip route | grep '^default'                              # default via 128.120.143.1 (ens1f0) ONLY
systemctl is-active warewulfd dnsmasq beegfs-mgmtd grafana-server
ss -ltnp | grep -E '192.168.5.31:(9873|3000)'           # warewulfd + grafana bound to .31
```

Expected: cluster connection `ipv4.method=auto`; `.31` present on `ens1f1`; exactly one default route, via the campus gateway; all four services `active`; warewulfd/grafana bound to `.31`.
**If a service failed to bind (DHCP-lease race):** set the cluster NM connection `ipv4.may-fail=no` so `network-online.target` waits for the lease, then reboot and re-verify. (Bake `may-fail=no` into the nmstate template / kickstart if needed and amend Task 1.)

- [ ] **Step 4: Verify storage**

```bash
ansible storage -m command -a "ip -4 addr show" | grep -E '192.168.5.(29|30)'
ansible storage -m command -a "nmcli -t -f ipv4.method connection show --active"
beegfs-ctl --listnodes --nodetype=storage --reachable   # both reachable
```

Expected: `.29/.30` still held (via DHCP, `ipv4.method=auto`); both storage nodes Ansible-reachable; both BeeGFS storage targets reachable.

- [ ] **Step 5: Roll the remaining compute nodes**

After the node-9 canary (Task 4) is healthy, power-cycle the rest (1,3,4,5,6,8) to re-provision onto the DHCP overlay. Then:

```bash
sinfo -N                                                # all nodes IDLE
for n in 1 3 4 5 6 8 9; do \
  ssh kvm-node-$n 'hostname; ip -4 addr show | grep -o "192.168.5.[0-9]*"; rpm -q vim-enhanced; mountpoint -q /mnt/beegfs && echo beegfs-ok'; done
```

Expected: every compute node IDLE, holding its pinned `.5` IP via DHCP, `vim-enhanced` installed, `/mnt/beegfs` mounted.

- [ ] **Step 6: Final idempotence check**

```bash
ansible-playbook ansible/site.yml --check
```

Expected: `changed=0` for the network tasks (nmstate apply reports not-changed by design; no drift).

---

## Notes for the executor

- **vim on head/storage** needs no new task — the `common` role already lists `vim-enhanced`; Task 6 Step 5's `rpm -q` (and an equivalent on head/storage) confirms it.
- **The head campus path is your safety net.** If the cluster NIC change misbehaves, campus SSH (`128.120.143.172`) is unaffected — recover there; never apply cluster-NIC changes via live imperative `nmcli`.
- **Compute Task 4 is head-only and exploratory** by design: the exact stock template filename is resolved by Step 1's discovery; everything downstream keys off that path.
