# BeeGFS Storage Tier Buildout Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stand up the BeeGFS shared filesystem on `kvm-node-10`/`kvm-node-11` (meta+storage, buddy-mirrored), register it with the head's `beegfs-mgmtd`, and mount `/home`, `/scratch`, `/opt/ohpc/pub` cluster-wide so jobs actually run.

**Architecture:** Five sequential stages with exit-criteria gates: (0) fix cluster-subnet repo egress; (1) install Rocky 9 on the two storage nodes from a templatized kickstart; (2) run the existing `storage` Ansible role to bring up meta+storage; (3) add buddy mirroring to the role; (4) flip `beegfs_storage_ready` and mount clients fleet-wide, verified by the cluster smoke test.

**Tech Stack:** Rocky 9 kickstart, Ansible (`common`+`storage` roles, ansible-vault), BeeGFS 7.4.6 (`beegfs-setup-*`, `beegfs-ctl`), the cluster SSH key (head `root@128.120.143.172`; storage nodes `root@192.168.5.29/.30` after install), workstation HTTP + BMC virtual media, `ipmitool` for power.

**Spec:** `docs/superpowers/specs/2026-06-18-beegfs-storage-tier-design.md`

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `ansible/group_vars/all/main.yml` | cluster-wide vars | add `root_ssh_pubkey`; later flip `beegfs_storage_ready` |
| `provision/kickstart/storage-node.ks.j2` | per-node Rocky 9 kickstart (templatized) | **create** (from `storage-node.ks`) |
| `ansible/render-kickstarts.yml` | render per-node kickstarts from inventory/group_vars | **create** |
| `provision/kickstart/storage-node.ks` | old fill-in template | **delete** (superseded by `.j2`) |
| `ansible/roles/storage/tasks/beegfs.yml` | storage role | add buddy-mirror group setup |

Stages 0/3 touch real config (offline-gated). Stages 1/2/4 are live: kickstart OS install (operator boots installer via BMC), the Ansible `storage` run, and client enablement. No unit-test harness exists for infra — gates are `bash -n`/`ksvalidator`/grep offline, then each stage's live **exit criteria**.

**Operator-assisted (live) steps need:** the storage-node BMC IPs + credentials (likely iLO-equivalent; confirm), workstation access to BMC virtual media, and the cluster gateway/DNS already in group_vars (`192.168.5.1`). Ask the operator before any node power-on or wipe.

---

## Task 1 (Stage 0): Fix cluster-subnet repo egress

**Prerequisite for everything** — both the OS install and BeeGFS packages need Rocky + BeeGFS + OpenHPC repos reachable from `192.168.5.0/24`. The head play currently dies at `common` "Base packages" with "Failed to download metadata for repo 'beegfs'".

- [ ] **Step 1: Reproduce + locate the failure (DNS vs route vs repo URL)**

On the head:
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 '
  echo "--- default route + resolver ---"; ip route show default; cat /etc/resolv.conf | grep -v "^#"
  echo "--- DNS resolve beegfs.io + rocky + ohpc ---"
  for h in www.beegfs.io dl.rockylinux.org repos.openhpc.community; do echo -n "$h -> "; getent hosts "$h" || echo FAIL; done
  echo "--- HTTPS reachability ---"
  for u in https://www.beegfs.io https://dl.rockylinux.org https://repos.openhpc.community; do echo -n "$u -> "; curl -sS -o /dev/null -w "%{http_code}\n" --max-time 8 "$u" || echo FAIL; done
  echo "--- dnf makecache (the actual failing op) ---"; dnf makecache --refresh 2>&1 | tail -15'
```
Interpret:
- `getent hosts` FAIL → **DNS problem** at the `.1` router (it is `cluster_dns`).
- DNS OK but `curl` FAIL/timeout → **routing/egress** problem (no path to the internet via `.1`).
- DNS + curl OK but `dnf` fails on one repo → a **stale/incorrect `.repo`** file or mirror outage.

- [ ] **Step 2: Apply the fix that matches the cause**

Pick exactly one based on Step 1:
- **DNS broken:** add a working resolver. Temporarily test with `8.8.8.8`:
  ```bash
  ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
    'echo "nameserver 8.8.8.8" >> /etc/resolv.conf && dnf makecache --refresh 2>&1 | tail -5'
  ```
  If that fixes it, make it durable: set the resolver in the node's network config (the head's nmstate / `cluster_dns` group_var if the router resolver is the wrong fix) and re-template. Record the durable change.
- **Routing/egress broken:** confirm with `ip route get 1.1.1.1` and `traceroute`; the `.1` router must provide the route. This is a router-side fix (operator) — escalate with the specific finding; do not guess at router config.
- **Stale repo file:** fix the offending `/etc/yum.repos.d/*.repo` (or `beegfs_repo_url` in `group_vars/all/main.yml`) to a reachable mirror; `dnf clean all && dnf makecache`.

- [ ] **Step 3: Exit criteria — repos reachable**

```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'dnf makecache --refresh 2>&1 | tail -3 && echo "EGRESS OK"'
```
Expected: makecache completes for BaseOS/AppStream + BeeGFS (+ OpenHPC) with no "All mirrors were tried"; prints `EGRESS OK`.

- [ ] **Step 4: Commit any durable repo/DNS change**

If Step 2 changed a tracked file (e.g. `group_vars/all/main.yml` `cluster_dns`, or a `.repo` template):
```bash
git add -A && git commit -m "fix(net): make Rocky/BeeGFS/OpenHPC repos reachable from the cluster subnet"
```
If the fix was router-side only (no repo change), note it in the PR description instead.

---

## Task 2 (Stage 1): Templatize the storage-node kickstart

**Files:**
- Create: `provision/kickstart/storage-node.ks.j2`
- Create: `ansible/render-kickstarts.yml`
- Modify: `ansible/group_vars/all/main.yml`
- Delete: `provision/kickstart/storage-node.ks`

- [ ] **Step 1: Add the root pubkey var to group_vars**

In `ansible/group_vars/all/main.yml`, after the `head_ip:` line, add:
```yaml
# Cluster root SSH public key (private half lives on the workstation) — used by kickstarts.
root_ssh_pubkey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOmSiTTnqe3Dpnzr/BJBtFZ9CvLZymmwXVbJge06pXEG fiehnlab-cluster-root 20260608"
```

- [ ] **Step 2: Create the templatized kickstart**

Create `provision/kickstart/storage-node.ks.j2` with exactly (Jinja vars resolved per-host by the render play; `bios_boot` defaults true and is overridden for UEFI in Task 3):
```jinja
# Rocky 9 — BeeGFS storage node {{ inventory_hostname }} ({{ ansible_host }})
# Rendered from storage-node.ks.j2 by ansible/render-kickstarts.yml. DO NOT edit the rendered file.
# Serve from workstation: python3 -m http.server 8000 ; boot installer with
#   inst.ks=http://<workstation-cluster-ip>:8000/provision/kickstart/rendered/{{ inventory_hostname }}.ks
text
lang en_US.UTF-8
keyboard us
timezone America/Los_Angeles --utc
rootpw --lock
sshkey --username=root "{{ root_ssh_pubkey }}"
network --device={{ storage_10g_mac }} --bootproto=static --ip={{ ansible_host }} --netmask=255.255.255.0 --gateway={{ cluster_gateway }} --nameserver={{ cluster_dns[0] }} --hostname={{ inventory_hostname }} --onboot=yes
url --url="https://dl.rockylinux.org/pub/rocky/9/BaseOS/x86_64/os/"
repo --name="AppStream" --baseurl="https://dl.rockylinux.org/pub/rocky/9/AppStream/x86_64/os/"
firewall --enabled --ssh
selinux --permissive
services --enabled=sshd,chronyd

# SAFETY GUARD — halts the install (no disk wipe) unless this machine carries the
# intended storage node's 10G NIC MAC. Turns "wipe whatever booted" into "wipe only the right box".
%pre --erroronfail --log=/tmp/ks-guard.log
EXPECT="{{ storage_10g_mac }}"
if ! grep -qix "$EXPECT" /sys/class/net/*/address; then
  echo "FATAL: NIC MAC $EXPECT not present — wrong machine for {{ inventory_hostname }}."
  echo "Refusing to partition/wipe this machine. MACs present:"; cat /sys/class/net/*/address
  exit 1
fi
echo "Guard OK: $EXPECT present — proceeding with {{ inventory_hostname }} install."
%end

# Disks: sda = OS; nvme0n1 untouched — BeeGFS meta+storage (partitioned by the storage role).
ignoredisk --only-use=sda
zerombr
clearpart --all --initlabel --drives=sda
{% if bios_boot | default(true) %}
part biosboot --fstype=biosboot --size=1 --ondisk=sda
{% else %}
part /boot/efi --fstype=efi --size=512 --ondisk=sda
{% endif %}
part /boot --fstype=xfs --size=1024 --ondisk=sda
part swap --size=8192 --ondisk=sda
part / --fstype=xfs --grow --ondisk=sda

%packages
@^minimal-environment
chrony
%end

reboot
```

- [ ] **Step 3: Add the per-host 10G MAC to inventory**

In `ansible/inventory/hosts.ini`, set the storage 10G MACs (used by the kickstart guard + network). Change the `[storage]` block to:
```ini
[storage]
kvm-node-10 ansible_host=192.168.5.29 storage_10g_mac=0c:c4:7a:78:a4:b7
kvm-node-11 ansible_host=192.168.5.30 storage_10g_mac=0c:c4:7a:7c:35:5d
```

- [ ] **Step 4: Create the render play**

Create `ansible/render-kickstarts.yml`:
```yaml
---
# Render per-node storage kickstarts locally from inventory/group_vars.
# Usage: cd ansible && ansible-playbook render-kickstarts.yml
- name: Render storage-node kickstarts
  hosts: storage
  connection: local
  gather_facts: false
  tasks:
    - name: Render {{ inventory_hostname }}.ks
      ansible.builtin.template:
        src: ../provision/kickstart/storage-node.ks.j2
        dest: "../provision/kickstart/rendered/{{ inventory_hostname }}.ks"
        mode: "0644"
      delegate_to: localhost
```

- [ ] **Step 5: Render + validate (gate)**

```bash
mkdir -p provision/kickstart/rendered
( cd ansible && ansible-playbook render-kickstarts.yml ) 2>&1 | tail -5
echo "--- rendered files ---"; ls provision/kickstart/rendered/
echo "--- no unresolved placeholders ---"; ! grep -rnE 'FILL_|\{\{' provision/kickstart/rendered/ && echo "NO PLACEHOLDERS"
echo "--- per-node values present ---"
grep -E 'ip=192.168.5.29|0c:c4:7a:78:a4:b7|hostname=kvm-node-10' provision/kickstart/rendered/kvm-node-10.ks | wc -l
grep -E 'ip=192.168.5.30|0c:c4:7a:7c:35:5d|hostname=kvm-node-11' provision/kickstart/rendered/kvm-node-11.ks | wc -l
echo "--- ksvalidator (best-effort) ---"; command -v ksvalidator && ksvalidator provision/kickstart/rendered/kvm-node-10.ks && ksvalidator provision/kickstart/rendered/kvm-node-11.ks || echo "ksvalidator unavailable — manual review"
```
Expected: both files rendered; `NO PLACEHOLDERS`; each grep count `3`; ksvalidator OK (or unavailable).

- [ ] **Step 6: Remove the old fill-in template, gitignore rendered output, commit**

```bash
git rm provision/kickstart/storage-node.ks
echo "provision/kickstart/rendered/" >> .gitignore
git add provision/kickstart/storage-node.ks.j2 ansible/render-kickstarts.yml ansible/inventory/hosts.ini ansible/group_vars/all/main.yml .gitignore
git commit -m "feat(provision): templatize storage-node kickstart (per-node render from inventory)"
```

---

## Task 3 (Stage 1): Install Rocky 9 on the storage nodes (live, operator-assisted)

**Destructive to each node's `sda` (OS disk) — intended; the nodes were never configured. `nvme0n1` is left untouched here.** Confirm with the operator before each node.

- [ ] **Step 1: Confirm BIOS vs UEFI; re-render if UEFI**

Ask the operator to check each R308.v6's firmware boot mode (BMC/Setup). If **UEFI**, re-render with `bios_boot=false`:
```bash
( cd ansible && ansible-playbook render-kickstarts.yml -e bios_boot=false )
```
(Default render is BIOS, matching the original kickstart's `biosboot`.)

- [ ] **Step 2: Serve the kickstarts over HTTP from the workstation**

The workstation must be reachable from the storage nodes' install environment. Serve the repo root:
```bash
cd /home/admin/Documents/Fiehnlab/cluster && python3 -m http.server 8000 &
ip -o -4 addr show | grep -E '192\.168\.5\.' | awk '{print "workstation cluster IP:", $4}'
```
Note the workstation's cluster IP for the `inst.ks=` URL.

- [ ] **Step 3: Power on / boot the Rocky 9 installer per node (operator)**

For each node (node-11 is currently OFF; node-10 may be up): via the BMC, attach the Rocky 9 boot ISO as virtual media, power on, and at the installer prompt set:
```
inst.ks=http://<workstation-cluster-ip>:8000/provision/kickstart/rendered/kvm-node-10.ks
```
(and `…/kvm-node-11.ks` for node-11). The `%pre` guard aborts if booted on the wrong box. Operator supplies BMC credentials.

- [ ] **Step 4: Exit criteria — OS installed + key-based SSH works**

After each node installs and reboots, from the head (plain `ssh root@<ip>` — the head already holds the cluster identity, as used for compute nodes throughout):
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 '
  for ip in 192.168.5.29 192.168.5.30; do
    echo -n "$ip: "; ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
      root@$ip "hostname; cat /etc/rocky-release; lsblk -dno NAME,SIZE | tr \"\n\" \" \"; echo" 2>&1 | tr "\n" " "; echo
  done'
```
Expected: each node returns its hostname, `Rocky Linux release 9.x`, and shows `sda` (OS) + `nvme0n1` (untouched) present. (If the head cannot key-auth to a freshly-installed node, run the SSH from the workstation with `-i /home/admin/.ssh/fiehnlab_cluster_ed25519` instead.)

---

## Task 4 (Stage 2): Bring up BeeGFS meta+storage via Ansible (live)

- [ ] **Step 1: Get the branch onto the head + confirm storage hosts reachable by Ansible**

Bundle the branch to the head (as in prior tasks), then:
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'cd /root/cluster && git checkout feat/beegfs-storage-tier && cd ansible && ansible storage -m ping 2>&1 | tail -8'
```
Expected: `kvm-node-10` and `kvm-node-11` → `SUCCESS`/`pong`.

- [ ] **Step 2: Run common + storage roles against the storage nodes**

```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'cd /root/cluster/ansible && ansible-playbook site.yml --limit storage 2>&1 | tail -30'
```
Expected: `common` + `storage` complete; `PLAY RECAP` shows `failed=0` for both storage nodes. (The `common` "Base packages" step now succeeds because Stage 0 fixed egress.)

- [ ] **Step 3: Exit criteria — meta + storage registered with mgmtd**

The head has no client config for `beegfs-ctl`; run it from a storage node (which the role configured), or pass `--cfgFile`. From the head:
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 '
  ssh -o BatchMode=yes -o StrictHostKeyChecking=no root@192.168.5.29 "
    beegfs-ctl --listnodes --nodetype=meta;
    beegfs-ctl --listnodes --nodetype=storage;
    beegfs-ctl --listtargets --nodetype=storage --state" 2>&1 | tail -20'
```
Expected: meta nodes 1 + 2 listed; storage nodes 1 + 2 listed; storage targets `101` + `201` present and `Online/Good`.

---

## Task 5 (Stage 3): Add buddy mirroring to the storage role

**Files:**
- Modify: `ansible/roles/storage/tasks/beegfs.yml`

- [ ] **Step 1: Confirm buddy-mirror tasks are absent (gate "fails")**

```bash
grep -c 'addmirrorgroup' ansible/roles/storage/tasks/beegfs.yml
```
Expected: `0`.

- [ ] **Step 2: Append buddy-mirror setup, run once from a single node**

In `ansible/roles/storage/tasks/beegfs.yml`, at the end of the file, add (runs only on the first storage host, after both nodes' meta+storage are up, so the automatic pairing sees both):
```yaml
# ---- Buddy mirroring (spec §5.3): pair meta + storage targets across the two storage nodes ----
# Run once (from the lowest beegfs id) so --automatic sees both nodes already registered.
- name: Define storage buddy mirror group (automatic pairing across both nodes)
  ansible.builtin.command: beegfs-ctl --addmirrorgroup --automatic --nodetype=storage --force
  run_once: true
  register: bmg_storage
  changed_when: "'successfully' in (bmg_storage.stdout | lower) or 'created' in (bmg_storage.stdout | lower)"
  failed_when: bmg_storage.rc != 0 and 'already' not in (bmg_storage.stdout + bmg_storage.stderr | lower)

- name: Define metadata buddy mirror group (automatic pairing across both nodes)
  ansible.builtin.command: beegfs-ctl --addmirrorgroup --automatic --nodetype=meta --force
  run_once: true
  register: bmg_meta
  changed_when: "'successfully' in (bmg_meta.stdout | lower) or 'created' in (bmg_meta.stdout | lower)"
  failed_when: bmg_meta.rc != 0 and 'already' not in (bmg_meta.stdout + bmg_meta.stderr | lower)

- name: Enable metadata mirroring on the root inode (required before data is written)
  ansible.builtin.command: beegfs-ctl --mirrormd
  run_once: true
  register: mirrormd
  changed_when: "'has been' in (mirrormd.stdout | lower) or 'success' in (mirrormd.stdout | lower)"
  failed_when: mirrormd.rc != 0 and 'already' not in (mirrormd.stdout + mirrormd.stderr | lower)
```

- [ ] **Step 3: Verify YAML + grep (gate "passes")**

```bash
grep -c 'addmirrorgroup' ansible/roles/storage/tasks/beegfs.yml   # expect 2
grep -c 'mirrormd' ansible/roles/storage/tasks/beegfs.yml          # expect >=1
python3 -c "import yaml; yaml.safe_load(open('ansible/roles/storage/tasks/beegfs.yml')); print('YAML OK')"
```
Expected: `2`, `>=1`, `YAML OK`.

- [ ] **Step 4: Commit**

```bash
git add ansible/roles/storage/tasks/beegfs.yml
git commit -m "feat(storage): buddy-mirror meta+storage across both nodes (HA per design §5.3)"
```

- [ ] **Step 5: Apply + exit criteria — mirror groups exist**

Re-run the storage role (bundle the new commit to the head first), then verify:
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'cd /root/cluster && git checkout feat/beegfs-storage-tier && cd ansible && ansible-playbook site.yml --limit storage 2>&1 | tail -15'
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'ssh -o BatchMode=yes -o StrictHostKeyChecking=no root@192.168.5.29 "beegfs-ctl --listmirrorgroups --nodetype=storage; beegfs-ctl --listmirrorgroups --nodetype=meta" 2>&1 | tail -12'
```
Expected: one storage mirror group and one meta mirror group, each pairing node 1 + node 2.

---

## Task 6 (Stage 4): Enable clients fleet-wide + verify jobs run

**Files:**
- Modify: `ansible/group_vars/all/main.yml`

- [ ] **Step 1: Flip the ready flag**

In `ansible/group_vars/all/main.yml`, change:
```yaml
beegfs_storage_ready: false
```
to:
```yaml
beegfs_storage_ready: true
```

- [ ] **Step 2: Commit**

```bash
git add ansible/group_vars/all/main.yml
git commit -m "feat(beegfs): enable storage clients (beegfs_storage_ready=true)"
```

- [ ] **Step 3: Deploy head client mount + binds, and storage-node clients**

Bundle to the head, then run the head + storage plays (these now pass the `beegfs_storage_ready` gate, mounting `/mnt/beegfs` and binding `/home`, `/scratch`, `/opt/ohpc/pub`):
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'cd /root/cluster && git checkout feat/beegfs-storage-tier && cd ansible && ansible-playbook site.yml --limit head,storage 2>&1 | tail -25'
```
Expected: head + storage plays `failed=0`; head shows `/mnt/beegfs`, `/home`, `/scratch`, `/opt/ohpc/pub` mounted.

- [ ] **Step 4: Mount BeeGFS on the compute nodes**

The compute image already enables `beegfs-client`; it just needs the now-working tier. Restart the client on each compute node (no reprovision needed):
```bash
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 '
  for n in 1 3 4 5 6 8 9; do ip="192.168.5.$((19+n))";
    ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=6 root@$ip \
      "systemctl restart beegfs-client && sleep 3 && findmnt -no SOURCE,FSTYPE /mnt/beegfs && echo kvm-node-$n OK || echo kvm-node-$n FAIL" 2>&1 | tr "\n" " "; echo
  done'
```
Expected: each node prints `beegfs_nodev … /mnt/beegfs` and `kvm-node-N OK`.

- [ ] **Step 5: Exit criteria — re-run the cluster smoke test (jobs actually run)**

Re-run the smoke test from the prior session (as user `admin` on the head):
```bash
scp -i /home/admin/.ssh/fiehnlab_cluster_ed25519 /tmp/cluster-smoke.sh root@128.120.143.172:/tmp/cluster-smoke.sh
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 'chmod 0644 /tmp/cluster-smoke.sh && su - admin -c "bash /tmp/cluster-smoke.sh"'
```
Expected: `srun -N7 hostname` returns all 7 nodes; `/localscratch` write OK on each; `HOME_OK`; `SCRATCH_OK`; `/home`, `/scratch`, `/opt/ohpc/pub` mounted on the compute node. (If `/tmp/cluster-smoke.sh` is gone, recreate it: srun hostname across compute, per-node `/localscratch` write, and BeeGFS `/home`+`/scratch` write tests.)

- [ ] **Step 6: Record outcome**

Update memory `g7-nodes-run-old-os-do-not-reprovision.md` (or a new `beegfs-storage-tier.md`): the storage tier is built (node-10/11 meta+storage, buddy-mirrored), `beegfs_storage_ready=true`, `/mnt/beegfs` mounts fleet-wide, and the smoke test passes — the cluster runs jobs end-to-end.

---

## Ship

After the smoke test passes, ship via `/gw:merge-it --skip-presentation` (GitGuardian advisory; `main` unprotected — squash-merge).

---

## Notes for the implementer

- **Stages are strictly sequential** — each task's exit criteria gate the next. Do not start Task 3 (wipe/install) until Task 1 (egress) passes, or Task 5 (mirror) until Task 4 shows both targets registered.
- **Operator/credentials:** Task 3 needs storage-node BMC access + power-on authorization (node-11 is OFF); confirm the BMC IPs/creds with the operator (the G7 iLO pattern may not apply to the R308.v6 storage boxes). Never store credentials.
- **Destructive scope:** Task 3 wipes each storage node's `sda` (OS) — intended. `nvme0n1` is partitioned fresh by the role (Task 4). No compute node or the head is touched destructively.
- **If Stage 0 can't be fixed quickly** (router-side egress needs someone else), stop after Task 1 and escalate — Tasks 2+ can be prepared offline but Tasks 3–6 are blocked on repos.
- **beegfs-ctl runs from a storage node** (it has the client config); the head runs only mgmtd. The buddy-mirror commands are guarded to be idempotent (`already` → no-op).
