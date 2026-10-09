# Slurm Cluster (OpenHPC 3 + Warewulf 4 + BeeGFS) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stand up the approved Slurm cluster design (spec: `docs/superpowers/specs/2026-06-03-slurm-cluster-design.md`) on the 10 reachable `kvm-node` servers: 1 head (`kvm-node-12`), 2 BeeGFS storage nodes (`kvm-node-10/11`), 7 PXE-provisioned compute nodes — with all repo artifacts (Ansible, scripts, configs) testable offline before any hardware is touched.

**Architecture:** `kvm-node-12` runs Warewulf 4 (PXE/DHCP/TFTP), `slurmctld`, `slurmdbd`+MariaDB, `beegfs-mgmtd`, chrony. Compute nodes boot **one** golden Rocky 9 + OpenHPC image (configless `slurmd`, Apptainer, BeeGFS client); local NVMe becomes per-node scratch via Warewulf ignition. `kvm-node-10/11` run buddy-mirrored BeeGFS meta+storage serving `/home`, `/scratch`, `/opt/ohpc/pub`. The 3 stateful nodes are fully described by Ansible in this repo.

**Tech Stack:** Rocky Linux 9, OpenHPC 3.x (Slurm, OpenMPI 5 + PMIx + UCX, Lmod), Warewulf 4, BeeGFS 7.4, Apptainer, Ansible (+ `ansible.posix`, `community.general`, `community.mysql` collections), bash test scripts in the repo's existing `check`/`check_not` style.

---

## ⚠️ Plan deviation from spec (needs the operator's sign-off before Task 12)

The spec's "Compute boot mode" decision says **thin-on-disk (persistent)**. Warewulf 4's supported provisioning model is **image-in-RAM (tmpfs root)** plus **ignition-managed local disks**. There is no mainline "write rootfs to disk and boot from it" mode in Warewulf 4.5/4.6. This plan implements the closest supported equivalent of the decision's *rationale* ("robust, low RAM footprint, local disk reusable as scratch"):

- root in tmpfs (image is ~1.5–2 GB; smallest node has 63 GB RAM → acceptable),
- a **16 GiB swap partition** on local disk (mitigates RAM pressure),
- the rest of local NVMe/SSD as **persistent `/scratch/local`** (survives reboots; ignition only recreates it if the filesystem is missing).

If true persistent root is a hard requirement, the alternative is stateful kickstart installs for compute nodes (the rejected Ansible-stateful design). Flagging, not deciding.

## Security posture note (accepted risk, recorded)

The compute image carries cluster secrets (`/etc/munge/munge.key`, BeeGFS `connauthfile`) and Warewulf serves it over unauthenticated HTTP. Known-MACs-only DHCP does not stop MAC spoofing on 192.168.5.0/24 — a spoofed host could fetch the image and its secrets. Accepted on the lab-controlled subnet (standard OpenHPC posture); the hardening path if subnet trust ever changes is Warewulf asset keys (`secure: true` in `warewulf.conf`) plus moving keys into per-node overlays. Recorded in `docs/runbooks/operations.md`.

## Required execution inputs (collected at the marked tasks — no defaults)

| Input | Where used | Collected in |
|---|---|---|
| `cluster_gateway` — today's default route on 192.168.5.0/24 (`ip route show default` on any node pre-wipe) | group_vars, kickstarts, Warewulf node config | Task 15 |
| `cluster_dns` — today's resolvers (`resolv.conf` on any node pre-wipe) | kickstarts, compute image | Task 15 |
| Head public uplink: IP/prefix/gateway/DNS on 128.120.143.0/24 for `kvm-node-12 eno1` | head role network config | Task 15 |
| Root SSH public key (the operator's) | kickstarts (`sshkey` directive) | Task 4 (fill before Task 16) |
| Storage nodes' 10G (X540) NIC names + MACs (identify with `ethtool -i`/`lspci`, then cable) | storage kickstarts | Task 15 |
| `kvm-node-9` confirmed BIOS PXE NIC/MAC (proposed `enp7s0f0` is a guess) | `inventory/macs.csv` correction if wrong | Task 15 |
| Cluster user list (name, uid, ssh pubkey) | `group_vars/all.yml` `cluster_users` | Task 19 |
| AWS ECR `account id` + `region` + per-user access keys | `group_vars/all.yml`, `/etc/profile.d/ecr.sh` | Task 20 |
| Ansible vault password (stored at `~/.fiehnlab-vault-pass`, never in repo) | MariaDB password, BeeGFS connauth secret | Task 2 |

## File map

```
ansible/
  ansible.cfg                       # inventory path, vault password file, become
  requirements.yml                  # ansible.posix, community.general, community.mysql
  inventory/hosts.ini               # head / storage groups (the 3 stateful nodes)
  group_vars/all/main.yml           # cluster-wide vars (IP plan, node map, users, ECR)
  group_vars/all/vault.yml          # ansible-vault: db password, beegfs connauth (encrypted)
  site.yml                          # common -> head -> storage
  roles/common/                     # hosts file, selinux, base pkgs, users
  roles/head/                       # network, chrony server, mariadb, slurmdbd, slurmctld,
                                    #   warewulf, beegfs-mgmtd(+client), apptainer/ECR
  roles/storage/                    # nvme partitioning, beegfs meta+storage(+client), chrony client
provision/kickstart/
  head-kvm-node-12.ks               # Rocky 9 stateful install, head disk layout
  storage-node.ks                   # Rocky 9 stateful install, storage disk layout
scripts/
  ww-register-nodes.sh              # macs.csv -> wwctl node add/set (+ignition disks); DRY_RUN mode
  test-ww-register-nodes.sh         # offline tests (existing check/check_not style)
  ww-build-image.sh                 # golden compute image build (wwctl); DRY_RUN mode
  test-ww-build-image.sh            # offline tests
validation/
  src/mpi_hello.c  src/Makefile     # MPI smoke source
  jobs/hello-array.sbatch           # array-job drill
  jobs/mpi-hello.sbatch             # 2-node MPI drill
  jobs/beegfs-throughput.sbatch     # striping/throughput drill
  jobs/ecr-pull.sbatch              # ECR container drill
docs/runbooks/
  preflight.md                      # physical-layer checklist + captured values
  operations.md                     # add node / patch image / add user / add storage / ECR token
  drills.md                         # HA failover, update, rebuild drill procedures + results
```

**Phasing:** Tasks 1–14 are **offline repo work** (testable on this workstation, TDD where there is logic). Tasks 15–21 are **hardware execution** (human at iLO/console required; each has explicit verification commands). Subagents can run 1–14 unattended; 15–21 are checkpointed with the operator.

---

## Phase 0 — Repo groundwork (offline)

### Task 1: Ansible skeleton

**Files:**
- Create: `ansible/ansible.cfg`
- Create: `ansible/requirements.yml`
- Create: `ansible/inventory/hosts.ini`
- Create: `ansible/group_vars/all/main.yml`
- Create: `ansible/site.yml`
- Create: `ansible/roles/common/tasks/main.yml` (stub task list so syntax-check passes)
- Create: `ansible/roles/head/tasks/main.yml` (stub)
- Create: `ansible/roles/storage/tasks/main.yml` (stub)

- [ ] **Step 1: Verify ansible is available (install if missing)**

```bash
command -v ansible-playbook || pipx install --include-deps ansible
ansible-playbook --version
```

Expected: version ≥ 2.14 (any recent ansible-core).

- [ ] **Step 2: Write the failing test (syntax-check against not-yet-written playbook)**

```bash
cd ansible 2>/dev/null && ansible-playbook --syntax-check site.yml
```

Expected: FAIL — `ansible/` does not exist yet.

- [ ] **Step 3: Create `ansible/ansible.cfg`**

```ini
[defaults]
inventory = inventory/hosts.ini
roles_path = roles
host_key_checking = False
interpreter_python = auto_silent
vault_password_file = ~/.fiehnlab-vault-pass

[privilege_escalation]
become = True
```

- [ ] **Step 4: Create `ansible/requirements.yml`**

```yaml
---
collections:
  - name: ansible.posix      # firewalld, authorized_key
  - name: community.general  # parted, nmcli
  - name: community.mysql    # mysql_db, mysql_user
```

- [ ] **Step 5: Create `ansible/inventory/hosts.ini`**

```ini
[head]
kvm-node-12 ansible_host=192.168.5.31

[storage]
kvm-node-10 ansible_host=192.168.5.29
kvm-node-11 ansible_host=192.168.5.30

[cluster:children]
head
storage
```

- [ ] **Step 6: Create `ansible/group_vars/all/main.yml`**

```yaml
---
ansible_user: root

cluster_name: fiehnlab
cluster_subnet: 192.168.5.0/24
cluster_netmask: 255.255.255.0
head_ip: 192.168.5.31

# ---- Filled in Task 15 (preflight) — site.yml asserts these are non-empty ----
cluster_gateway: ""        # `ip route show default` on a pre-wipe node
cluster_dns: []            # resolvers from a pre-wipe node, e.g. ["128.120.x.y"]
head_public_ip: ""         # kvm-node-12 eno1 on campus VLAN, e.g. 128.120.143.x/24
head_public_gateway: ""

# Full node->IP map (spec §5.2: node-N -> 192.168.5.(19+N)); drives /etc/hosts
cluster_nodes:
  - { name: kvm-node-1,  ip: 192.168.5.20 }
  - { name: kvm-node-3,  ip: 192.168.5.22 }
  - { name: kvm-node-4,  ip: 192.168.5.23 }
  - { name: kvm-node-5,  ip: 192.168.5.24 }
  - { name: kvm-node-6,  ip: 192.168.5.25 }
  - { name: kvm-node-7,  ip: 192.168.5.26 }   # reserved, currently unreachable
  - { name: kvm-node-8,  ip: 192.168.5.27 }
  - { name: kvm-node-9,  ip: 192.168.5.28 }
  - { name: kvm-node-10, ip: 192.168.5.29 }
  - { name: kvm-node-11, ip: 192.168.5.30 }
  - { name: kvm-node-12, ip: 192.168.5.31 }

# ---- Filled in Task 19 ----
cluster_users: []
# cluster_users:
#   - { name: admin, uid: 2001, comment: "Cluster operator",
#       pubkey: "ssh-ed25519 AAAA... admin@ucdavis.edu" }

# ---- Filled in Task 20 ----
ecr_account_id: ""
ecr_region: ""

# Flipped to true in Task 18 once BeeGFS storage tier is up
beegfs_storage_ready: false

ohpc_release_rpm: "http://repos.openhpc.community/OpenHPC/3/EL_9/x86_64/ohpc-release-3-1.el9.x86_64.rpm"
beegfs_repo_url: "https://www.beegfs.io/release/beegfs_7.4.6/dists/beegfs-rhel9.repo"
```

- [ ] **Step 7: Create `ansible/site.yml`**

```yaml
---
- name: Common baseline (all stateful nodes)
  hosts: cluster
  pre_tasks:
    - name: Refuse to run with unfilled preflight inputs
      ansible.builtin.assert:
        that:
          - cluster_gateway | length > 0
          - cluster_dns | length > 0
        fail_msg: "Fill cluster_gateway / cluster_dns in group_vars/all/main.yml (Task 15 preflight) first."
  roles:
    - common

- name: Head node (Warewulf, Slurm control plane, BeeGFS mgmtd)
  hosts: head
  roles:
    - head

- name: Storage nodes (BeeGFS meta + storage)
  hosts: storage
  roles:
    - storage
```

- [ ] **Step 8: Create the three role stubs** — identical content in `ansible/roles/common/tasks/main.yml`, `ansible/roles/head/tasks/main.yml`, `ansible/roles/storage/tasks/main.yml`:

```yaml
---
# Populated in later tasks.
```

- [ ] **Step 9: Install collections and run the test**

```bash
cd ansible && ansible-galaxy collection install -r requirements.yml && ansible-playbook --syntax-check site.yml
```

Expected: `playbook: site.yml` (exit 0).

- [ ] **Step 10: Commit**

```bash
git add ansible/
git commit -m "feat(ansible): skeleton — inventory, group vars, site.yml, role stubs"
```

### Task 2: Secrets vault

**Files:**
- Create: `ansible/group_vars/all/vault.yml` (ansible-vault encrypted)
- Create: `ansible/group_vars/all/vault.yml.example` (plaintext template)
- Modify: `.gitignore`

- [ ] **Step 1: Create vault password file (outside the repo) and the encrypted vault**

```bash
[ -f ~/.fiehnlab-vault-pass ] || (umask 077 && openssl rand -hex 24 > ~/.fiehnlab-vault-pass)
cd ansible
cat > /tmp/vault-plain.yml <<EOF
---
vault_slurmdbd_db_password: "$(openssl rand -hex 16)"
vault_beegfs_conn_auth: "$(openssl rand -hex 32)"
EOF
ansible-vault encrypt /tmp/vault-plain.yml --output group_vars/all/vault.yml
rm /tmp/vault-plain.yml
```

- [ ] **Step 2: Create `ansible/group_vars/all/vault.yml.example`**

```yaml
---
# Encrypted twin lives at group_vars/all/vault.yml (ansible-vault,
# password file: ~/.fiehnlab-vault-pass). Recreate with:
#   ansible-vault create group_vars/all/vault.yml
vault_slurmdbd_db_password: "CHANGE-ME-hex"
vault_beegfs_conn_auth: "CHANGE-ME-64-hex-chars"
```

- [ ] **Step 3: Append to `.gitignore`**

```
# ansible runtime
ansible/*.retry
ansible/collections/
```

- [ ] **Step 4: Verify vault decrypts and syntax-check still passes**

```bash
cd ansible && ansible-vault view group_vars/all/vault.yml | head -2 && ansible-playbook --syntax-check site.yml
```

Expected: shows `---` and `vault_slurmdbd_db_password: ...`; syntax-check exit 0.

- [ ] **Step 5: Commit** (the encrypted vault is safe to commit; the password file is not in the repo)

```bash
git add ansible/group_vars/all/vault.yml ansible/group_vars/all/vault.yml.example .gitignore
git commit -m "feat(ansible): encrypted vault for db password and beegfs connauth"
```

### Task 3: `common` role (hosts, selinux, base packages, users)

**Files:**
- Modify: `ansible/roles/common/tasks/main.yml`
- Create: `ansible/roles/common/templates/hosts.j2`

- [ ] **Step 1: Create `ansible/roles/common/templates/hosts.j2`**

```jinja
127.0.0.1   localhost localhost.localdomain
::1         localhost localhost.localdomain
{% for n in cluster_nodes %}
{{ n.ip }}  {{ n.name }}
{% endfor %}
```

- [ ] **Step 2: Replace `ansible/roles/common/tasks/main.yml`**

```yaml
---
- name: Set hostname
  ansible.builtin.hostname:
    name: "{{ inventory_hostname }}"

- name: Cluster /etc/hosts
  ansible.builtin.template:
    src: hosts.j2
    dest: /etc/hosts
    mode: "0644"

- name: SELinux permissive (OpenHPC/Warewulf reference posture)
  ansible.posix.selinux:
    policy: targeted
    state: permissive

- name: Base packages
  ansible.builtin.dnf:
    name: [chrony, vim-enhanced, tmux, git, tar, lsof, python3-PyMySQL]
    state: present

- name: Cluster groups
  ansible.builtin.group:
    name: "{{ item.name }}"
    gid: "{{ item.uid }}"
  loop: "{{ cluster_users }}"

- name: Cluster users (fixed uid/gid so BeeGFS files agree across nodes)
  ansible.builtin.user:
    name: "{{ item.name }}"
    uid: "{{ item.uid }}"
    group: "{{ item.name }}"
    comment: "{{ item.comment | default('') }}"
    shell: /bin/bash
  loop: "{{ cluster_users }}"

- name: Authorized keys
  ansible.posix.authorized_key:
    user: "{{ item.name }}"
    key: "{{ item.pubkey }}"
  loop: "{{ cluster_users }}"
```

- [ ] **Step 3: Test**

```bash
cd ansible && ansible-playbook --syntax-check site.yml
```

Expected: exit 0.

- [ ] **Step 4: Commit**

```bash
git add ansible/roles/common/
git commit -m "feat(ansible): common role — hosts, selinux, base packages, cluster users"
```

### Task 4: Kickstarts + preflight runbook

**Files:**
- Create: `provision/kickstart/head-kvm-node-12.ks`
- Create: `provision/kickstart/storage-node.ks`
- Create: `docs/runbooks/preflight.md`

These boxes are 2010–2016 era; the layouts below assume **legacy BIOS** (`biosboot` partition). The runbook includes a UEFI check; if a box turns out UEFI, replace `biosboot` with `part /boot/efi --fstype=efi --size=600`.

- [ ] **Step 1: Create `provision/kickstart/head-kvm-node-12.ks`**

```
# Rocky 9 — head node kvm-node-12 (Warewulf/slurmctld/slurmdbd/beegfs-mgmtd)
# Serve from workstation:  python3 -m http.server 8000
# At installer boot prompt: inst.ks=http://<workstation-ip>:8000/provision/kickstart/head-kvm-node-12.ks
text
lang en_US.UTF-8
keyboard us
timezone America/Los_Angeles --utc
rootpw --lock
# FILL-IN (Task 15/16): root pubkey, gateway, nameserver
sshkey --username=root "FILL_ROOT_SSH_PUBKEY"
network --device=eno2 --bootproto=static --ip=192.168.5.31 --netmask=255.255.255.0 --gateway=FILL_GATEWAY --nameserver=FILL_DNS --hostname=kvm-node-12 --onboot=yes
firewall --enabled --ssh
selinux --permissive
services --enabled=sshd,chronyd

# Disks: sda(74G RAID vol)=OS, sdb(697G RAID vol)=/var/lib/warewulf, nvme untouched (spare)
ignoredisk --only-use=sda,sdb
zerombr
clearpart --all --initlabel --drives=sda,sdb
part biosboot --fstype=biosboot --size=1 --ondisk=sda
part /boot --fstype=xfs --size=1024 --ondisk=sda
part swap --size=8192 --ondisk=sda
part / --fstype=xfs --grow --ondisk=sda
part /var/lib/warewulf --fstype=xfs --grow --ondisk=sdb

%packages
@^minimal-environment
chrony
%end

reboot
```

- [ ] **Step 2: Create `provision/kickstart/storage-node.ks`**

```
# Rocky 9 — BeeGFS storage nodes kvm-node-10 (.29) / kvm-node-11 (.30)
# Copy per node and FILL-IN: ip, 10G NIC MAC (from preflight), gateway, dns, hostname, pubkey.
# NIC is addressed by MAC so renamed interfaces can't bite:
text
lang en_US.UTF-8
keyboard us
timezone America/Los_Angeles --utc
rootpw --lock
sshkey --username=root "FILL_ROOT_SSH_PUBKEY"
network --device=FILL_10G_MAC --bootproto=static --ip=FILL_IP --netmask=255.255.255.0 --gateway=FILL_GATEWAY --nameserver=FILL_DNS --hostname=FILL_HOSTNAME --onboot=yes
firewall --enabled --ssh
selinux --permissive
services --enabled=sshd,chronyd

# Disks: sda(186G SSD)=OS; nvme0n1 untouched — BeeGFS meta+storage (partitioned by Ansible)
ignoredisk --only-use=sda
zerombr
clearpart --all --initlabel --drives=sda
part biosboot --fstype=biosboot --size=1 --ondisk=sda
part /boot --fstype=xfs --size=1024 --ondisk=sda
part swap --size=8192 --ondisk=sda
part / --fstype=xfs --grow --ondisk=sda

%packages
@^minimal-environment
chrony
%end

reboot
```

- [ ] **Step 3: Validate kickstart syntax (best-effort — install pykickstart if available)**

```bash
command -v ksvalidator && ksvalidator provision/kickstart/head-kvm-node-12.ks && ksvalidator provision/kickstart/storage-node.ks || echo "ksvalidator unavailable — reviewed manually"
```

Expected: no errors (FILL_ placeholders are valid string values to ksvalidator).

- [ ] **Step 4: Create `docs/runbooks/preflight.md`**

```markdown
# Preflight Runbook — physical layer before any wipe (spec §7/§10)

Record every captured value **in this file and in `ansible/group_vars/all/main.yml`**, then commit.

## A. Capture from the running (pre-wipe) machines — do FIRST
- [ ] `ip route show default` on any 192.168.5.x node → `cluster_gateway = ______`
- [ ] `cat /etc/resolv.conf` on the same node → `cluster_dns = ______`
- [ ] Campus uplink plan for kvm-node-12 eno1 (IP/prefix/gw on 128.120.143.0/24,
      from lab IT): `head_public_ip = ______`, `head_public_gateway = ______`
- [ ] Back up anything still wanted from the old swarm nodes (spec says clean slate — confirm).

## B. Storage nodes (kvm-node-10/11)
- [ ] Identify the X540 10G ports: `lspci | grep -i x540` + `for n in /sys/class/net/*; do echo "$n: $(ethtool -i $(basename $n) | grep driver)"; done`
      (X540 driver = `ixgbe`; the I210 1G ports = `igb`). Record names+MACs:
      node-10 10G NIC = ______ MAC = ______ ; node-11 10G NIC = ______ MAC = ______
- [ ] Cable both X540 ports to 10G switch ports; verify `ethtool <nic> | grep Speed` → 10000Mb/s.
- [ ] kvm-node-10 current eno2 negotiates 100Mb — replace cable / move switch port; re-verify.

## C. kvm-node-9 (fat compute)
- [ ] Confirm BIOS PXE NIC: enter BIOS/iLO, check which NIC has PXE enabled; or PXE-boot it
      once with head dnsmasq proxyDHCP active and watch `journalctl -u dnsmasq -f` for the MAC.
      If it differs from `enp7s0f0` / `00:25:90:4f:51:0c`: correct `inventory/macs.csv`
      (proposed row) and re-run `scripts/test-ww-register-nodes.sh`. Confirmed MAC = ______

## D. All compute nodes (1,3,4,5,6,8,9)
- [ ] Set BIOS boot order: **PXE (on the provisioning NIC) first**, disk second.
      G7s: RBSU (F9) → Standard Boot Order. Old Ubuntu on local disk becomes unreachable dead weight.

## E. Head node (kvm-node-12)
- [ ] Cable eno1 (`0c:c4:7a:6b:70:da`) to the campus/public VLAN.
- [ ] Confirm BIOS vs UEFI (Setup screen). If UEFI: swap `biosboot` line in kickstarts
      for `part /boot/efi --fstype=efi --size=600`.

## F. kvm-node-7
- [ ] Diagnose via iLO / physical check. Not a blocker — rejoins later via
      `docs/runbooks/operations.md` § "Add a compute node".
```

- [ ] **Step 5: Commit**

```bash
git add provision/ docs/runbooks/preflight.md
git commit -m "feat(provision): Rocky 9 kickstarts for stateful nodes + preflight runbook"
```

### Task 5: `ww-register-nodes.sh` (TDD)

Turns `inventory/macs.csv` (proposed rows) into `wwctl` node registration + ignition disk layout. Excludes the stateful nodes; IP rule `node-N → 192.168.5.(19+N)`.

**Files:**
- Create: `scripts/test-ww-register-nodes.sh`
- Create: `scripts/ww-register-nodes.sh`

- [ ] **Step 1: Write the failing test `scripts/test-ww-register-nodes.sh`** (same harness style as `test-extract-macs.sh`)

```bash
#!/usr/bin/env bash
#
# test-ww-register-nodes.sh — offline tests for ww-register-nodes.sh (DRY_RUN).
# Covers: wwctl command shape, IP rule (19+N), stateful-node exclusion,
# MAC-less node skip, per-model ignition disk layout, gateway requirement,
# and quoted CSV fields containing commas (multi-IP NICs).
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }
check_not(){ if grep -qE "$2" "$3"; then echo "  FAIL: $1 — pattern '$2' unexpectedly found in $3"; fail=1
  else echo "  ok: $1"; fi; }

# fixture: same columns as inventory/macs.csv
cat > "$TMP/macs.csv" <<'EOF'
"node","nic","pxe_mac","runtime_mac","state","speed","ipv4","proposed_provisioning","notes"
"kvm-node-1","ens2f0","78:e3:b5:f5:27:f0","78:e3:b5:f5:27:f0","up","10000Mb","192.168.5.20/24,10.0.0.5/24","yes","multi-IP, field has commas"
"kvm-node-1","ens2f1","78:e3:b5:f5:27:f4","78:e3:b5:f5:27:f4","down","-1Mb","","no",""
"kvm-node-7","","","","","","","no","unreachable — collect when node returns"
"kvm-node-9","enp7s0f0","00:25:90:4f:51:0c","aa:04:45:88:8e:aa","up","1000Mb","","yes","confirm against BIOS PXE port"
"kvm-node-10","eno2","0c:c4:7a:78:a0:03","0c:c4:7a:78:a0:03","up","100Mb","192.168.5.29/24","yes",""
"kvm-node-12","eno2","0c:c4:7a:6b:70:db","0c:c4:7a:6b:70:db","up","1000Mb","192.168.5.31/24","yes",""
EOF

echo "running ww-register-nodes.sh (dry run)..."
CSV="$TMP/macs.csv" GATEWAY=192.168.5.1 DRY_RUN=1 "$DIR/ww-register-nodes.sh" > "$TMP/out.txt" 2>"$TMP/err.txt" \
  || { echo "FAIL: exited non-zero"; cat "$TMP/err.txt"; exit 1; }
OUT="$TMP/out.txt"

check "node-1 added with IP from 19+N rule" 'wwctl node add kvm-node-1 .*--ipaddr 192\.168\.5\.20' "$OUT"
check "node-1 uses PXE MAC and netdev" '--hwaddr 78:e3:b5:f5:27:f0 --netdev ens2f0' "$OUT"
check "gateway and netmask present" '--gateway 192\.168\.5\.1' "$OUT"
check "node-9 added on enp7s0f0 with derived .28" 'wwctl node add kvm-node-9 .*--ipaddr 192\.168\.5\.28 .*--netdev enp7s0f0' "$OUT"
check "G7 ignition: swap+scratch on nvme0n1" 'wwctl node set kvm-node-1 .*--diskname /dev/nvme0n1' "$OUT"
check "node-9 ignition: scratch on sdb" 'wwctl node set kvm-node-9 .*--diskname /dev/sdb' "$OUT"
check_not "storage node-10 never registered" 'wwctl node add kvm-node-10' "$OUT"
check_not "head node-12 never registered" 'wwctl node add kvm-node-12' "$OUT"
check_not "MAC-less node-7 not registered" 'wwctl node add kvm-node-7' "$OUT"
check "node-7 skip is reported" 'kvm-node-7.*skip' "$TMP/err.txt"
check_not "non-proposed NIC rows ignored" 'ens2f1' "$OUT"

# gateway is mandatory
if CSV="$TMP/macs.csv" DRY_RUN=1 "$DIR/ww-register-nodes.sh" >/dev/null 2>&1; then
  echo "  FAIL: missing GATEWAY did not error"; fail=1
else echo "  ok: missing GATEWAY errors out"; fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run it to verify it fails**

```bash
chmod +x scripts/test-ww-register-nodes.sh && ./scripts/test-ww-register-nodes.sh
```

Expected: FAIL (`ww-register-nodes.sh: No such file`).

- [ ] **Step 3: Write `scripts/ww-register-nodes.sh`**

```bash
#!/usr/bin/env bash
#
# ww-register-nodes.sh — register compute nodes in Warewulf from inventory/macs.csv
# (proposed_provisioning=yes rows). Stateful nodes (head + storage) are excluded.
# IP rule (spec §5.2): kvm-node-N -> 192.168.5.(19+N).
# Ignition disk layout per model:
#   G7 (nodes 1,3,4,5,6,8) : /dev/nvme0n1 -> p1 swap 16GiB, p2 scratch (rest) ext4 /scratch/local
#   kvm-node-9 (fat)       : /dev/sdb -> p1 swap 16GiB, p2 scratch; /dev/sdd -> p1 scratch2
# Scratch filesystems are NOT wiped on reboot (persistent); recreated only if missing.
#
# Usage (on the head node):
#   GATEWAY=<cluster gw> ./scripts/ww-register-nodes.sh
# Env: CSV=inventory/macs.csv  EXCLUDE="kvm-node-10 kvm-node-11 kvm-node-12"
#      IMAGE=rocky9  DRY_RUN=1 (print wwctl commands instead of executing)
set -euo pipefail

CSV="${CSV:-inventory/macs.csv}"
EXCLUDE="${EXCLUDE:-kvm-node-10 kvm-node-11 kvm-node-12}"
IMAGE="${IMAGE:-rocky9}"
NETMASK="${NETMASK:-255.255.255.0}"
: "${GATEWAY:?set GATEWAY to the 192.168.5.0/24 default gateway (preflight runbook)}"

run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "$@"; else "$@"; fi; }

run wwctl profile set --yes default --container "$IMAGE"

# Parse with a real CSV reader — quoted fields may contain commas (multi-IP
# NICs, notes). Same approach as extract-macs.sh. Emits one TAB-separated
# "node nic pxe_mac" line per usable proposed row; warns for nodes without one.
parse_csv(){ python3 - "$1" <<'EOF'
import csv, sys
nodes, proposed = [], {}
with open(sys.argv[1]) as f:
    for row in csv.DictReader(f):
        if row['node'] not in nodes:
            nodes.append(row['node'])
        if row['proposed_provisioning'] == 'yes' and row['pxe_mac']:
            proposed[row['node']] = (row['nic'], row['pxe_mac'])
for n in nodes:
    if n in proposed:
        print(f"{n}\t{proposed[n][0]}\t{proposed[n][1]}")
    else:
        print(f"WARN: {n} has no usable PXE MAC — skip", file=sys.stderr)
EOF
}

parse_csv "$CSV" | while IFS=$'\t' read -r node nic pxe_mac; do
  case " $EXCLUDE " in *" $node "*) continue ;; esac

  n=${node##*-}
  ip="192.168.5.$((19 + n))"

  run wwctl node add "$node" \
    --ipaddr "$ip" --hwaddr "$pxe_mac" --netdev "$nic" \
    --netmask "$NETMASK" --gateway "$GATEWAY"

  if [ "$node" = "kvm-node-9" ]; then
    run wwctl node set --yes "$node" \
      --diskname /dev/sdb --diskwipe \
      --partname swap --partsize 16384 --partcreate --partnumber 1 \
      --fsname swap --fsformat swap --fspath swap
    run wwctl node set --yes "$node" \
      --diskname /dev/sdb \
      --partname scratch --partcreate --partnumber 2 \
      --fsname scratch --fsformat ext4 --fspath /scratch/local
    run wwctl node set --yes "$node" \
      --diskname /dev/sdd --diskwipe \
      --partname scratch2 --partcreate --partnumber 1 \
      --fsname scratch2 --fsformat ext4 --fspath /scratch/local2
  else
    run wwctl node set --yes "$node" \
      --diskname /dev/nvme0n1 --diskwipe \
      --partname swap --partsize 16384 --partcreate --partnumber 1 \
      --fsname swap --fsformat swap --fspath swap
    run wwctl node set --yes "$node" \
      --diskname /dev/nvme0n1 \
      --partname scratch --partcreate --partnumber 2 \
      --fsname scratch --fsformat ext4 --fspath /scratch/local
  fi
done

run wwctl overlay build
echo "done. verify with: wwctl node list -a" >&2
```

- [ ] **Step 4: Run tests until green**

```bash
chmod +x scripts/ww-register-nodes.sh && ./scripts/test-ww-register-nodes.sh
```

Expected: `ALL PASS`.

- [ ] **Step 5: shellcheck (if installed) + commit**

```bash
command -v shellcheck && shellcheck scripts/ww-register-nodes.sh || true
git add scripts/ww-register-nodes.sh scripts/test-ww-register-nodes.sh
git commit -m "feat(scripts): warewulf node registration from macs.csv with ignition disks (TDD)"
```

> **Note for executor:** exact `wwctl node set` disk/partition flag names vary slightly between Warewulf 4.5.x point releases. The dry-run tests lock our intended interface; on the head node (Task 17) verify against `wwctl node set --help` and adjust the script + tests together in one commit if a flag is renamed.

### Task 6: `head` role — network + chrony server

**Files:**
- Create: `ansible/roles/head/tasks/network.yml`
- Create: `ansible/roles/head/tasks/chrony.yml`
- Create: `ansible/roles/head/templates/chrony-server.conf.j2`
- Modify: `ansible/roles/head/tasks/main.yml`

- [ ] **Step 1: Create `ansible/roles/head/tasks/network.yml`**

```yaml
---
- name: Public uplink eno1 (campus VLAN) — static
  community.general.nmcli:
    conn_name: eno1-public
    ifname: eno1
    type: ethernet
    ip4: "{{ head_public_ip }}"
    gw4: "{{ head_public_gateway }}"
    dns4: "{{ cluster_dns }}"
    state: present
    autoconnect: true
  when: head_public_ip | length > 0

- name: Cluster NIC eno2 in trusted firewalld zone (PXE/DHCP/TFTP/slurm/beegfs)
  ansible.posix.firewalld:
    zone: trusted
    interface: eno2
    permanent: true
    immediate: true
    state: enabled

- name: Public NIC eno1 in public zone (ssh only)
  ansible.posix.firewalld:
    zone: public
    interface: eno1
    permanent: true
    immediate: true
    state: enabled
  when: head_public_ip | length > 0
```

> Spec §5.2: the existing 192.168.5.0/24 gateway stays the compute egress; head NAT is fallback-only and **not** built here.

- [ ] **Step 2: Create `ansible/roles/head/templates/chrony-server.conf.j2`**

```
pool 2.rocky.pool.ntp.org iburst
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
allow {{ cluster_subnet }}
local stratum 10
```

- [ ] **Step 3: Create `ansible/roles/head/tasks/chrony.yml`**

```yaml
---
- name: Chrony server config (cluster time source — Munge needs sync)
  ansible.builtin.template:
    src: chrony-server.conf.j2
    dest: /etc/chrony.conf
    mode: "0644"
  notify: restart chronyd

- name: Chrony enabled
  ansible.builtin.systemd:
    name: chronyd
    enabled: true
    state: started
```

- [ ] **Step 4: Replace `ansible/roles/head/tasks/main.yml` and add handlers** (`ansible/roles/head/handlers/main.yml`)

`tasks/main.yml`:
```yaml
---
- ansible.builtin.import_tasks: network.yml
- ansible.builtin.import_tasks: chrony.yml
```

`handlers/main.yml` (create now with all handlers later tasks notify):
```yaml
---
- name: restart chronyd
  ansible.builtin.systemd: { name: chronyd, state: restarted }
- name: restart slurmctld
  ansible.builtin.systemd: { name: slurmctld, state: restarted }
- name: restart slurmdbd
  ansible.builtin.systemd: { name: slurmdbd, state: restarted }
- name: restart mariadb
  ansible.builtin.systemd: { name: mariadb, state: restarted }
```

- [ ] **Step 5: Test + commit**

```bash
cd ansible && ansible-playbook --syntax-check site.yml && cd ..
git add ansible/roles/head/
git commit -m "feat(ansible): head role — uplink, firewalld zones, chrony server"
```

### Task 7: `head` role — MariaDB + slurmdbd

**Files:**
- Create: `ansible/roles/head/tasks/mariadb.yml`
- Create: `ansible/roles/head/templates/slurmdbd-mariadb.cnf.j2`
- Create: `ansible/roles/head/templates/slurmdbd.conf.j2`
- Modify: `ansible/roles/head/tasks/main.yml`

- [ ] **Step 1: Create `ansible/roles/head/templates/slurmdbd-mariadb.cnf.j2`**

```ini
# Slurm accounting recommendations (slurmdbd docs)
[mysqld]
innodb_buffer_pool_size=1024M
innodb_log_file_size=64M
innodb_lock_wait_timeout=900
```

- [ ] **Step 2: Create `ansible/roles/head/templates/slurmdbd.conf.j2`**

```
AuthType=auth/munge
DbdHost=localhost
SlurmUser=slurm
DebugLevel=info
LogFile=/var/log/slurm/slurmdbd.log
PidFile=/var/run/slurmdbd.pid
StorageType=accounting_storage/mysql
StorageHost=localhost
StorageUser=slurm
StoragePass={{ vault_slurmdbd_db_password }}
StorageLoc=slurm_acct_db
```

- [ ] **Step 3: Create `ansible/roles/head/tasks/mariadb.yml`**

```yaml
---
- name: MariaDB server
  ansible.builtin.dnf:
    name: mariadb-server
    state: present

- name: MariaDB tuning for slurmdbd
  ansible.builtin.template:
    src: slurmdbd-mariadb.cnf.j2
    dest: /etc/my.cnf.d/slurmdbd.cnf
    mode: "0644"
  notify: restart mariadb

- name: MariaDB running
  ansible.builtin.systemd:
    name: mariadb
    enabled: true
    state: started

- name: Accounting database
  community.mysql.mysql_db:
    name: slurm_acct_db
    state: present
    login_unix_socket: /var/lib/mysql/mysql.sock

- name: Slurm DB user
  community.mysql.mysql_user:
    name: slurm
    host: localhost
    password: "{{ vault_slurmdbd_db_password }}"
    priv: "slurm_acct_db.*:ALL"
    state: present
    login_unix_socket: /var/lib/mysql/mysql.sock
```

- [ ] **Step 4: Append to `ansible/roles/head/tasks/main.yml`**

```yaml
- ansible.builtin.import_tasks: mariadb.yml
```

- [ ] **Step 5: Test + commit**

```bash
cd ansible && ansible-playbook --syntax-check site.yml && cd ..
git add ansible/roles/head/
git commit -m "feat(ansible): head role — mariadb + slurmdbd config for accounting"
```

### Task 8: `head` role — OpenHPC, Munge, slurmctld (slurm.conf)

**Files:**
- Create: `ansible/roles/head/tasks/slurm.yml`
- Create: `ansible/roles/head/templates/slurm.conf.j2`
- Create: `ansible/roles/head/templates/cgroup.conf.j2`
- Create: `ansible/roles/head/templates/job_container.conf.j2`
- Modify: `ansible/roles/head/tasks/main.yml`

- [ ] **Step 1: Create `ansible/roles/head/templates/slurm.conf.j2`**

```
# {{ ansible_managed }} — single source of truth; compute nodes fetch it via configless slurmd
ClusterName={{ cluster_name }}
SlurmctldHost=kvm-node-12({{ head_ip }})
SlurmctldParameters=enable_configless
AuthType=auth/munge
SlurmUser=slurm
StateSaveLocation=/var/spool/slurmctld
SlurmdSpoolDir=/var/spool/slurmd
ReturnToService=2
RebootProgram=/usr/sbin/reboot

# Scheduling / enforcement
SelectType=select/cons_tres
SelectTypeParameters=CR_Core_Memory
ProctrackType=proctrack/cgroup
TaskPlugin=task/affinity,task/cgroup
JobAcctGatherType=jobacct_gather/cgroup
JobContainerType=job_container/tmpfs
PrologFlags=contain
MpiDefault=pmix
TmpFS=/scratch/local

# Accounting (spec: slurmdbd day one)
AccountingStorageType=accounting_storage/slurmdbd
AccountingStorageHost=kvm-node-12
JobAcctGatherFrequency=30

SlurmctldLogFile=/var/log/slurm/slurmctld.log
SlurmdLogFile=/var/log/slurm/slurmd.log

# ---- Nodes (RealMemory conservative; true values from `slurmd -C` in Task 17) ----
NodeName=kvm-node-[1,3-6,8] Sockets=2 CoresPerSocket=6 ThreadsPerCore=2 RealMemory=57000 TmpDisk=900000 Feature=g7
NodeName=kvm-node-9 Sockets=2 CoresPerSocket=6 ThreadsPerCore=2 RealMemory=245000 TmpDisk=1800000 Feature=bigmem

# ---- Partitions (spec §5.4) ----
PartitionName=compute Nodes=kvm-node-[1,3-6,8],kvm-node-9 Default=YES MaxTime=7-00:00:00 State=UP
PartitionName=mpi Nodes=kvm-node-[1,3-6,8] OverSubscribe=EXCLUSIVE MaxTime=2-00:00:00 State=UP
PartitionName=bigmem Nodes=kvm-node-9 MaxTime=7-00:00:00 State=UP
```

- [ ] **Step 2: Create `ansible/roles/head/templates/cgroup.conf.j2`**

```
ConstrainCores=yes
ConstrainRAMSpace=yes
ConstrainSwapSpace=yes
ConstrainDevices=yes
```

- [ ] **Step 3: Create `ansible/roles/head/templates/job_container.conf.j2`**

```
# Per-job private /tmp on node-local scratch
AutoBasePath=true
BasePath=/scratch/local
```

- [ ] **Step 4: Create `ansible/roles/head/tasks/slurm.yml`**

```yaml
---
- name: EPEL + OpenHPC release
  ansible.builtin.dnf:
    name:
      - epel-release
      - "{{ ohpc_release_rpm }}"
    state: present
    disable_gpg_check: true

- name: OpenHPC server stack (slurmctld, slurmdbd, munge) + dev toolchain for users
  ansible.builtin.dnf:
    name:
      - ohpc-base
      - ohpc-slurm-server
      - lmod-ohpc
      - gnu13-compilers-ohpc
      - openmpi5-pmix-gnu13-ohpc
    state: present

- name: Generate munge key (authority for the whole cluster)
  ansible.builtin.command: /usr/sbin/mungekey --create --keyfile=/etc/munge/munge.key
  args:
    creates: /etc/munge/munge.key

- name: Munge key permissions
  ansible.builtin.file:
    path: /etc/munge/munge.key
    owner: munge
    group: munge
    mode: "0400"

- name: Munge running
  ansible.builtin.systemd:
    name: munge
    enabled: true
    state: started

- name: Slurm dirs
  ansible.builtin.file:
    path: "{{ item }}"
    state: directory
    owner: slurm
    group: slurm
    mode: "0755"
  loop: [/var/spool/slurmctld, /var/log/slurm]

- name: slurm.conf / cgroup.conf / job_container.conf
  ansible.builtin.template:
    src: "{{ item }}.j2"
    dest: "/etc/slurm/{{ item }}"
    mode: "0644"
  loop: [slurm.conf, cgroup.conf, job_container.conf]
  notify: restart slurmctld

- name: slurmdbd.conf (0600, owner slurm — slurmdbd refuses otherwise)
  ansible.builtin.template:
    src: slurmdbd.conf.j2
    dest: /etc/slurm/slurmdbd.conf
    owner: slurm
    group: slurm
    mode: "0600"
  notify: restart slurmdbd

- name: slurmdbd then slurmctld running
  ansible.builtin.systemd:
    name: "{{ item }}"
    enabled: true
    state: started
  loop: [slurmdbd, slurmctld]
```

- [ ] **Step 5: Append to `ansible/roles/head/tasks/main.yml`**

```yaml
- ansible.builtin.import_tasks: slurm.yml
```

- [ ] **Step 6: Test + commit**

```bash
cd ansible && ansible-playbook --syntax-check site.yml && cd ..
git add ansible/roles/head/
git commit -m "feat(ansible): head role — OpenHPC slurmctld/slurmdbd, munge, partitions"
```

### Task 9: `head` role — Warewulf

> **⚠️ SUPERSEDED (2026-06-08): the DHCP design changed to proxyDHCP via dnsmasq** (the `192.168.5.1` router owns DHCP and can't be disabled; it reserves node IPs by MAC). The code blocks below are the original ISC-dhcpd version; the **merged `ansible/roles/head/` files are authoritative** (dnsmasq proxyDHCP, `dhcp/tftp enabled: false`, no `deny unknown-clients`). See spec §5.2 and preflight §H.1.

**Files:**
- Create: `ansible/roles/head/tasks/warewulf.yml`
- Create: `ansible/roles/head/templates/warewulf.conf.j2`
- Modify: `ansible/roles/head/tasks/main.yml`

- [ ] **Step 1: Create `ansible/roles/head/templates/warewulf.conf.j2`**

```yaml
ipaddr: {{ head_ip }}
netmask: {{ cluster_netmask }}
network: 192.168.5.0
warewulf:
  port: 9873
  secure: false
  update interval: 60
  autobuild overlays: true
  host overlay: true
dhcp:
  enabled: true
  # dummy range — dhcpd requires one, but unknown clients are denied (below);
  # real nodes get fixed-address host entries from their registered MACs
  range start: 192.168.5.240
  range end: 192.168.5.244
  systemd name: dhcpd
tftp:
  enabled: true
  systemd name: tftp
nfs:
  enabled: false
```

- [ ] **Step 2: Create `ansible/roles/head/tasks/warewulf.yml`**

```yaml
---
- name: Warewulf 4 (OpenHPC build) + dhcp/tftp
  ansible.builtin.dnf:
    name: [warewulf-ohpc, dhcp-server, tftp-server, ipxe-bootimgs]
    state: present

- name: warewulf.conf
  ansible.builtin.template:
    src: warewulf.conf.j2
    dest: /etc/warewulf/warewulf.conf
    mode: "0644"

- name: dhcpd answers known node MACs only (spec §5.2)
  ansible.builtin.lineinfile:
    path: /etc/warewulf/dhcp/dhcpd.conf.ww
    line: "    deny unknown-clients;"
    insertafter: '^\s*subnet .* \{'
    state: present

- name: warewulfd running
  ansible.builtin.systemd:
    name: warewulfd
    enabled: true
    state: started

- name: Configure provisioning services (dhcpd, tftp, hosts, ssh keys)
  ansible.builtin.command: wwctl configure --all
  changed_when: true
```

- [ ] **Step 3: Append to `ansible/roles/head/tasks/main.yml`**

```yaml
- ansible.builtin.import_tasks: warewulf.yml
```

- [ ] **Step 4: Test + commit**

```bash
cd ansible && ansible-playbook --syntax-check site.yml && cd ..
git add ansible/roles/head/
git commit -m "feat(ansible): head role — warewulf provisioning, known-MACs-only dhcp"
```

### Task 10: `head` role — BeeGFS mgmtd + head client mounts

**Files:**
- Create: `ansible/roles/head/tasks/beegfs.yml`
- Create: `ansible/roles/head/templates/connauthfile.j2`
- Modify: `ansible/roles/head/tasks/main.yml`

- [ ] **Step 1: Create `ansible/roles/head/templates/connauthfile.j2`** (shared by head/storage roles via role-relative copies — keep one template per role to keep roles self-contained; identical content)

```
{{ vault_beegfs_conn_auth }}
```

- [ ] **Step 2: Create `ansible/roles/head/tasks/beegfs.yml`**

```yaml
---
- name: BeeGFS repo
  ansible.builtin.get_url:
    url: "{{ beegfs_repo_url }}"
    dest: /etc/yum.repos.d/beegfs.repo
    mode: "0644"

- name: BeeGFS mgmtd + tools (+client bits for the head mount)
  ansible.builtin.dnf:
    name: [beegfs-mgmtd, beegfs-utils, beegfs-client, beegfs-helperd, kernel-devel, gcc, make]
    state: present

- name: Connection auth secret (all beegfs services require it)
  ansible.builtin.template:
    src: connauthfile.j2
    dest: /etc/beegfs/connauthfile
    mode: "0400"

- name: Initialize mgmtd store
  ansible.builtin.command: /opt/beegfs/sbin/beegfs-setup-mgmtd -p /var/lib/beegfs/mgmtd
  args:
    creates: /var/lib/beegfs/mgmtd/format.conf

- name: Point services at the connauth file
  ansible.builtin.lineinfile:
    path: "/etc/beegfs/{{ item }}"
    regexp: '^connAuthFile\s*='
    line: "connAuthFile = /etc/beegfs/connauthfile"
  loop: [beegfs-mgmtd.conf, beegfs-client.conf, beegfs-helperd.conf]

- name: mgmtd running
  ansible.builtin.systemd:
    name: beegfs-mgmtd
    enabled: true
    state: started

# ---- Client side: only once the storage tier exists (Task 18 flips the var) ----
- name: Configure head as beegfs client
  ansible.builtin.command: "/opt/beegfs/sbin/beegfs-setup-client -m {{ head_ip }}"
  args:
    creates: /etc/beegfs/beegfs-mounts.conf.bak   # setup-client writes a .bak alongside
  when: beegfs_storage_ready | bool

- name: Mountpoint config
  ansible.builtin.copy:
    dest: /etc/beegfs/beegfs-mounts.conf
    content: "/mnt/beegfs /etc/beegfs/beegfs-client.conf\n"
    mode: "0644"
  when: beegfs_storage_ready | bool

- name: helperd + client running
  ansible.builtin.systemd:
    name: "{{ item }}"
    enabled: true
    state: started
  loop: [beegfs-helperd, beegfs-client]
  when: beegfs_storage_ready | bool

- name: Bind shared trees over local paths (head)
  ansible.posix.mount:
    src: "/mnt/beegfs/{{ item.sub }}"
    path: "{{ item.path }}"
    fstype: none
    opts: bind,nofail,x-systemd.requires=beegfs-client.service
    state: mounted
  loop:
    - { sub: home, path: /home }
    - { sub: scratch, path: /scratch }
    - { sub: opt-ohpc-pub, path: /opt/ohpc/pub }
  when: beegfs_storage_ready | bool
```

- [ ] **Step 3: Append to `ansible/roles/head/tasks/main.yml`**

```yaml
- ansible.builtin.import_tasks: beegfs.yml
```

- [ ] **Step 4: Test + commit**

```bash
cd ansible && ansible-playbook --syntax-check site.yml && cd ..
git add ansible/roles/head/
git commit -m "feat(ansible): head role — beegfs mgmtd, connauth, gated client mounts"
```

### Task 11: `storage` role — BeeGFS meta + storage

**Files:**
- Replace: `ansible/roles/storage/tasks/main.yml`
- Create: `ansible/roles/storage/templates/connauthfile.j2` (same content as head's)
- Create: `ansible/roles/storage/templates/chrony-client.conf.j2`
- Create: `ansible/group_vars/storage.yml`

- [ ] **Step 1: Create `ansible/group_vars/storage.yml`**

```yaml
---
# BeeGFS numeric service IDs must be unique and stable per node
beegfs_ids:
  kvm-node-10: 1
  kvm-node-11: 2
```

- [ ] **Step 2: Create `ansible/roles/storage/templates/chrony-client.conf.j2`**

```
server {{ head_ip }} iburst
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
```

- [ ] **Step 3: Create `ansible/roles/storage/templates/connauthfile.j2`**

```
{{ vault_beegfs_conn_auth }}
```

- [ ] **Step 4: Replace `ansible/roles/storage/tasks/main.yml`**

```yaml
---
- name: Chrony client (sync to head)
  ansible.builtin.template:
    src: chrony-client.conf.j2
    dest: /etc/chrony.conf
    mode: "0644"
  notify: restart chronyd

- name: BeeGFS repo
  ansible.builtin.get_url:
    url: "{{ beegfs_repo_url }}"
    dest: /etc/yum.repos.d/beegfs.repo
    mode: "0644"

- name: BeeGFS meta + storage + client
  ansible.builtin.dnf:
    name: [beegfs-meta, beegfs-storage, beegfs-utils, beegfs-client, beegfs-helperd,
           kernel-devel, gcc, make]
    state: present

# ---- NVMe layout (spec §5.3): p1 meta 100GiB ext4, p2 storage rest xfs ----
- name: Partition nvme0n1 — meta
  community.general.parted:
    device: /dev/nvme0n1
    label: gpt
    number: 1
    state: present
    part_start: 0%
    part_end: 100GiB

- name: Partition nvme0n1 — storage
  community.general.parted:
    device: /dev/nvme0n1
    label: gpt
    number: 2
    state: present
    part_start: 100GiB
    part_end: 100%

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

- name: Connection auth secret
  ansible.builtin.template:
    src: connauthfile.j2
    dest: /etc/beegfs/connauthfile
    mode: "0400"

- name: Initialize meta service
  ansible.builtin.command: >
    /opt/beegfs/sbin/beegfs-setup-meta -p /data/beegfs/meta
    -s {{ beegfs_ids[inventory_hostname] }} -m {{ head_ip }}
  args:
    creates: /data/beegfs/meta/format.conf

- name: Initialize storage service (target id = <node-id>01)
  ansible.builtin.command: >
    /opt/beegfs/sbin/beegfs-setup-storage -p /data/beegfs/storage
    -s {{ beegfs_ids[inventory_hostname] }}
    -i {{ beegfs_ids[inventory_hostname] }}01 -m {{ head_ip }}
  args:
    creates: /data/beegfs/storage/format.conf

- name: Point services at the connauth file
  ansible.builtin.lineinfile:
    path: "/etc/beegfs/{{ item }}"
    regexp: '^connAuthFile\s*='
    line: "connAuthFile = /etc/beegfs/connauthfile"
  loop: [beegfs-meta.conf, beegfs-storage.conf, beegfs-client.conf, beegfs-helperd.conf]

- name: meta + storage running
  ansible.builtin.systemd:
    name: "{{ item }}"
    enabled: true
    state: started
  loop: [beegfs-meta, beegfs-storage]

# Storage nodes are also clients (spec §5.1)
- name: Configure as beegfs client
  ansible.builtin.command: "/opt/beegfs/sbin/beegfs-setup-client -m {{ head_ip }}"
  args:
    creates: /etc/beegfs/beegfs-mounts.conf.bak
  when: beegfs_storage_ready | bool

- name: Mountpoint config
  ansible.builtin.copy:
    dest: /etc/beegfs/beegfs-mounts.conf
    content: "/mnt/beegfs /etc/beegfs/beegfs-client.conf\n"
    mode: "0644"
  when: beegfs_storage_ready | bool

- name: helperd + client running
  ansible.builtin.systemd:
    name: "{{ item }}"
    enabled: true
    state: started
  loop: [beegfs-helperd, beegfs-client]
  when: beegfs_storage_ready | bool
```

Also create `ansible/roles/storage/handlers/main.yml`:

```yaml
---
- name: restart chronyd
  ansible.builtin.systemd: { name: chronyd, state: restarted }
```

- [ ] **Step 5: Test + commit**

```bash
cd ansible && ansible-playbook --syntax-check site.yml && cd ..
git add ansible/roles/storage/ ansible/group_vars/storage.yml
git commit -m "feat(ansible): storage role — nvme layout, beegfs meta/storage/client"
```

### Task 12: `ww-build-image.sh` — the golden compute image (TDD)

⛔ **Gate: resolve the “Plan deviation” section with the operator before building this task.**

**Files:**
- Create: `scripts/test-ww-build-image.sh`
- Create: `scripts/ww-build-image.sh`

- [ ] **Step 1: Write the failing test `scripts/test-ww-build-image.sh`**

> **Superseded for WW 4.7:** the real `ww-build-image.sh`/test were reworked to install via `dnf --installroot` + `chroot` (not `wwctl exec`). See `docs/superpowers/specs/2026-06-10-ww-build-image-dnf-installroot-design.md`.

```bash
#!/usr/bin/env bash
#
# test-ww-build-image.sh — offline tests for ww-build-image.sh (DRY_RUN).
# Locks the build sequence: import -> repos -> packages -> configs -> module -> syncuser -> build.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check(){ if grep -qE "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

DRY_RUN=1 HEAD_IP=192.168.5.31 DNS="1.2.3.4" "$DIR/ww-build-image.sh" > "$TMP/out.txt" 2>&1 \
  || { echo "FAIL: exited non-zero"; cat "$TMP/out.txt"; exit 1; }
OUT="$TMP/out.txt"

check "imports rocky9 base image"        'wwctl image import .*rockylinux:9 rocky9' "$OUT"
check "installs into rootfs via installroot" 'dnf --installroot=[^ ]*rocky9/rootfs .* install' "$OUT"
check "installs the slurmd daemon"           'slurm-slurmd-ohpc' "$OUT"
check "installs apptainer"               'apptainer' "$OUT"
check "installs beegfs client"           'beegfs-client' "$OUT"
check "configless slurmd points at head" 'conf-server 192\.168\.5\.31' "$OUT"
check "chrony points at head"            'server 192\.168\.5\.31 iburst' "$OUT"
check "beegfs kernel module built for image kernel" 'KDIR=/usr/src/kernels' "$OUT"
check "users synced into image"          'wwctl image syncuser --write rocky9' "$OUT"
check "image built last"                 'wwctl image build rocky9' "$OUT"
# build must come after syncuser
[ "$(grep -n 'syncuser' "$OUT" | head -1 | cut -d: -f1)" -lt \
  "$(grep -n 'image build rocky9' "$OUT" | head -1 | cut -d: -f1)" ] \
  && echo "  ok: syncuser precedes build" || { echo "  FAIL: build before syncuser"; fail=1; }

# HEAD_IP is mandatory
if DRY_RUN=1 DNS=1.2.3.4 HEAD_IP= "$DIR/ww-build-image.sh" >/dev/null 2>&1; then
  echo "  FAIL: missing HEAD_IP did not error"; fail=1
else echo "  ok: missing HEAD_IP errors out"; fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run to verify it fails**

```bash
chmod +x scripts/test-ww-build-image.sh && ./scripts/test-ww-build-image.sh
```

Expected: FAIL (script missing).

- [ ] **Step 3: Write `scripts/ww-build-image.sh`**

```bash
#!/usr/bin/env bash
#
# ww-build-image.sh — build the single golden compute image (spec §5.6 payoff).
# Runs on the head node as root. Idempotent: re-running re-applies configs and rebuilds.
#
# Usage:  HEAD_IP=192.168.5.31 DNS="x.x.x.x[ y.y.y.y]" ./scripts/ww-build-image.sh
# Env:    IMAGE=rocky9  DRY_RUN=1 (print instead of execute)
set -euo pipefail

IMAGE="${IMAGE:-rocky9}"
: "${HEAD_IP:?set HEAD_IP (cluster IP of kvm-node-12)}"
: "${DNS:?set DNS (space-separated resolvers, from preflight)}"
OHPC_RPM="${OHPC_RPM:-http://repos.openhpc.community/OpenHPC/3/EL_9/x86_64/ohpc-release-3-1.el9.x86_64.rpm}"
CHROOT="/var/lib/warewulf/chroots/${IMAGE}/rootfs"

run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "$@"; else "$@"; fi; }
# write <path-in-chroot> <<EOF ... — in dry-run, echo a marker line with the content
write(){ local p="$1"; local c; c="$(cat)"
  if [ "${DRY_RUN:-0}" = "1" ]; then echo "WRITE ${CHROOT}${p}: ${c}"
  else printf '%s\n' "$c" > "${CHROOT}${p}"; fi; }

# 1. Base image
run wwctl container import "docker://ghcr.io/warewulf/warewulf-rockylinux:9" "$IMAGE" || true

# 2. Repos inside the chroot (EPEL, OpenHPC, BeeGFS — beegfs repo copied from head)
run wwctl container exec "$IMAGE" -- bash -c "dnf -y install epel-release && dnf -y install ${OHPC_RPM}"
run cp /etc/yum.repos.d/beegfs.repo "${CHROOT}/etc/yum.repos.d/beegfs.repo"

# 3. Packages: kernel + slurm client (configless) + lmod + apptainer + beegfs client + chrony
#    MPI toolchain (gnu13/openmpi5/ucx) is NOT baked in — it arrives via the shared
#    /opt/ohpc/pub (BeeGFS), same tree the head installs. Lmod in the image reads it.
run wwctl container exec "$IMAGE" -- dnf -y install \
  kernel ohpc-base-compute ohpc-slurm-client lmod-ohpc chrony apptainer \
  beegfs-client beegfs-helperd beegfs-utils kernel-devel gcc make

# 4. Cluster auth + identity
run cp /etc/munge/munge.key "${CHROOT}/etc/munge/munge.key"
run wwctl container exec "$IMAGE" -- bash -c "chown munge:munge /etc/munge/munge.key && chmod 0400 /etc/munge/munge.key"
run cp /etc/beegfs/connauthfile "${CHROOT}/etc/beegfs/connauthfile"
run wwctl container exec "$IMAGE" -- chmod 0400 /etc/beegfs/connauthfile

# 5. Configless slurmd -> head
write /etc/sysconfig/slurmd <<EOF
SLURMD_OPTIONS="--conf-server ${HEAD_IP}"
EOF

# 6. Time + DNS (static resolv.conf; stop NetworkManager rewriting it)
write /etc/chrony.conf <<EOF
server ${HEAD_IP} iburst
driftfile /var/lib/chrony/drift
makestep 1.0 3
rtcsync
EOF
{ for d in $DNS; do echo "nameserver $d"; done; } | write /etc/resolv.conf
write /etc/NetworkManager/conf.d/90-dns-none.conf <<EOF
[main]
dns=none
EOF

# 7. BeeGFS client config + mounts (units tolerate the storage tier being down)
run wwctl container exec "$IMAGE" -- /opt/beegfs/sbin/beegfs-setup-client -m "$HEAD_IP"
run wwctl container exec "$IMAGE" -- bash -c "sed -i 's|^connAuthFile.*|connAuthFile = /etc/beegfs/connauthfile|' /etc/beegfs/beegfs-client.conf /etc/beegfs/beegfs-helperd.conf"
write /etc/beegfs/beegfs-mounts.conf <<EOF
/mnt/beegfs /etc/beegfs/beegfs-client.conf
EOF
for m in "home /home" "scratch /scratch" "opt-ohpc-pub /opt/ohpc/pub"; do
  sub="${m%% *}"; where="${m##* }"
  unit="$(echo "${where#/}" | tr '/' '-').mount"
  write "/etc/systemd/system/${unit}" <<EOF
[Unit]
Requires=beegfs-client.service
After=beegfs-client.service
[Mount]
What=/mnt/beegfs/${sub}
Where=${where}
Type=none
Options=bind
[Install]
WantedBy=multi-user.target
EOF
done

# 8. Build beegfs kernel module against the IMAGE kernel (not the head's),
#    then disable on-boot autobuild so nodes never need gcc at runtime.
run wwctl container exec "$IMAGE" -- bash -c '
  KVER=$(rpm -q kernel --qf "%{VERSION}-%{RELEASE}.%{ARCH}\n" | sort -V | tail -1)
  make -j -C /opt/beegfs/src/client/client_module_7/build KDIR=/usr/src/kernels/$KVER || exit 1
  install -D /opt/beegfs/src/client/client_module_7/build/beegfs.ko \
    /lib/modules/$KVER/extra/beegfs.ko
  depmod -a $KVER
  sed -i "s/^buildEnabled.*/buildEnabled=false/" /etc/beegfs/beegfs-client-autobuild.conf || true'

# 9. Services
run wwctl container exec "$IMAGE" -- bash -c 'systemctl enable munge slurmd chronyd beegfs-helperd beegfs-client home.mount scratch.mount opt-ohpc-pub.mount; systemctl disable firewalld 2>/dev/null || true'

# 10. Users (from head /etc/passwd — created by ansible) then final build
run wwctl container syncuser --write "$IMAGE"
run wwctl container build "$IMAGE"
echo "image '$IMAGE' built. nodes pick it up on next PXE boot." >&2
```

- [ ] **Step 4: Run tests until green**

```bash
chmod +x scripts/ww-build-image.sh && ./scripts/test-ww-build-image.sh
```

Expected: `ALL PASS`.

- [ ] **Step 5: Commit**

```bash
git add scripts/ww-build-image.sh scripts/test-ww-build-image.sh
git commit -m "feat(scripts): golden compute image build — openhpc, configless slurmd, beegfs, apptainer (TDD)"
```

> **Executor notes:** (a) `wwctl container exec` triggers an automatic rebuild on exit — the explicit final `build` guarantees one even if intermediate steps were skipped. (b) The BeeGFS client module source dir is versioned (`client_module_7`); if the path differs on the installed version, `ls /opt/beegfs/src/client/` and fix script+test together. (c) The image deliberately omits the MPI toolchain — it comes from BeeGFS `/opt/ohpc/pub` (Task 18 seeds it from the head).

### Task 13: `head` role — Apptainer + AWS CLI + ECR login helper

**Files:**
- Create: `ansible/roles/head/tasks/containers.yml`
- Create: `ansible/roles/head/templates/ecr.sh.j2`
- Create: `ansible/roles/head/files/ecr-login`
- Modify: `ansible/roles/head/tasks/main.yml`

- [ ] **Step 1: Create `ansible/roles/head/files/ecr-login`**

```bash
#!/usr/bin/env bash
# ecr-login — refresh the ~12h ECR token for apptainer pulls (spec §5.5).
# Token lands in $HOME/.apptainer — /home is on BeeGFS, so one login on the
# head is visible to every compute node. Re-run when pulls start failing,
# or from cron: 0 */8 * * * /usr/local/bin/ecr-login
set -euo pipefail
[ -r /etc/profile.d/ecr.sh ] && . /etc/profile.d/ecr.sh
: "${ECR_ACCOUNT:?ECR_ACCOUNT unset — fill ecr_account_id in ansible group_vars}"
: "${ECR_REGION:?ECR_REGION unset — fill ecr_region in ansible group_vars}"
aws ecr get-login-password --region "$ECR_REGION" |
  apptainer registry login --username AWS --password-stdin \
    "docker://${ECR_ACCOUNT}.dkr.ecr.${ECR_REGION}.amazonaws.com"
echo "ECR token refreshed for ${ECR_ACCOUNT}/${ECR_REGION} (valid ~12h)"
```

- [ ] **Step 2: Create `ansible/roles/head/templates/ecr.sh.j2`**

```bash
export ECR_ACCOUNT="{{ ecr_account_id }}"
export ECR_REGION="{{ ecr_region }}"
```

- [ ] **Step 3: Create `ansible/roles/head/tasks/containers.yml`**

```yaml
---
- name: Apptainer + unzip
  ansible.builtin.dnf:
    name: [apptainer, unzip]
    state: present

- name: AWS CLI v2 (not packaged for EL9)
  ansible.builtin.unarchive:
    src: https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
    dest: /opt
    remote_src: true
    creates: /opt/aws/install

- name: Install AWS CLI
  ansible.builtin.command: /opt/aws/install --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli
  args:
    creates: /usr/local/bin/aws

- name: ECR environment
  ansible.builtin.template:
    src: ecr.sh.j2
    dest: /etc/profile.d/ecr.sh
    mode: "0644"
  when: ecr_account_id | length > 0

- name: ecr-login helper
  ansible.builtin.copy:
    src: ecr-login
    dest: /usr/local/bin/ecr-login
    mode: "0755"
```

- [ ] **Step 4: Append to `ansible/roles/head/tasks/main.yml`**

```yaml
- ansible.builtin.import_tasks: containers.yml
```

- [ ] **Step 5: Test + commit**

```bash
cd ansible && ansible-playbook --syntax-check site.yml && cd ..
git add ansible/roles/head/
git commit -m "feat(ansible): head role — apptainer, aws cli, ecr-login helper"
```

### Task 14: Validation suite + operations runbooks

**Files:**
- Create: `validation/src/mpi_hello.c`, `validation/src/Makefile`
- Create: `validation/jobs/hello-array.sbatch`, `validation/jobs/mpi-hello.sbatch`, `validation/jobs/beegfs-throughput.sbatch`, `validation/jobs/ecr-pull.sbatch`
- Create: `docs/runbooks/drills.md`, `docs/runbooks/operations.md`

- [ ] **Step 1: Create `validation/src/mpi_hello.c`**

```c
#include <mpi.h>
#include <stdio.h>
#include <unistd.h>

int main(int argc, char **argv) {
    int rank, size;
    char host[256];
    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);
    gethostname(host, sizeof(host));
    printf("rank %d/%d on %s\n", rank, size, host);
    MPI_Finalize();
    return 0;
}
```

- [ ] **Step 2: Create `validation/src/Makefile`**

```make
# usage (on head): module load gnu13 openmpi5 && make
mpi_hello: mpi_hello.c
	mpicc -O2 -o $@ $<

clean:
	rm -f mpi_hello
```

- [ ] **Step 3: Create the four job scripts**

`validation/jobs/hello-array.sbatch`:
```bash
#!/bin/bash
#SBATCH --job-name=hello-array
#SBATCH --partition=compute
#SBATCH --array=1-16
#SBATCH --output=/scratch/%u/hello-array-%A_%a.out
echo "task ${SLURM_ARRAY_TASK_ID} on $(hostname) tmp=$(df -h /tmp | tail -1)"
sleep 10
```

`validation/jobs/mpi-hello.sbatch`:
```bash
#!/bin/bash
#SBATCH --job-name=mpi-hello
#SBATCH --partition=mpi
#SBATCH --nodes=2
#SBATCH --ntasks-per-node=12
#SBATCH --exclusive
#SBATCH --output=/scratch/%u/mpi-hello-%j.out
module load gnu13 openmpi5
srun --mpi=pmix /scratch/$USER/mpi_hello
```

`validation/jobs/beegfs-throughput.sbatch`:
```bash
#!/bin/bash
#SBATCH --job-name=beegfs-bw
#SBATCH --partition=compute
#SBATCH --array=1-4
#SBATCH --output=/scratch/%u/beegfs-bw-%A_%a.out
# 4 nodes writing 4 GiB each — aggregate should exceed a single stream
# (striping across both storage targets, spec §8)
out=/scratch/$USER/bw-test-${SLURM_ARRAY_TASK_ID}.dat
dd if=/dev/zero of="$out" bs=1M count=4096 oflag=direct conv=fsync 2>&1 | tail -1
rm -f "$out"
```

`validation/jobs/ecr-pull.sbatch`:
```bash
#!/bin/bash
#SBATCH --job-name=ecr-pull
#SBATCH --partition=compute
#SBATCH --output=/scratch/%u/ecr-pull-%j.out
# Requires a prior `ecr-login` on the head (token in BeeGFS $HOME, spec §5.5)
. /etc/profile.d/ecr.sh 2>/dev/null || true
: "${ECR_ACCOUNT:?}" "${ECR_REGION:?}"
img="docker://${ECR_ACCOUNT}.dkr.ecr.${ECR_REGION}.amazonaws.com/cfb:latest"
apptainer pull --force "/tmp/ecr-test.sif" "$img"
apptainer inspect /tmp/ecr-test.sif
```

- [ ] **Step 4: Create `docs/runbooks/drills.md`**

```markdown
# Validation drills (spec §8) — procedures + results log

Run after Task 21 setup; record output snippets under each drill.

**One-time setup per user** (Slurm does not create `--output` directories):
`mkdir -p /scratch/$USER`

## 1. Provisioning smoke
`sinfo` on head → booted node shows `idle`. Result: ____

## 2. Auth/sched integration
`srun -N1 hostname && sacct -X --format=JobID,JobName,State | tail -3` → COMPLETED. Result: ____

## 3. Array job
`sbatch validation/jobs/hello-array.sbatch` → `sacct -j <id> | grep -c COMPLETED` ≥ 16. Result: ____

## 4. MPI job
On head: `module load gnu13 openmpi5 && make -C validation/src && cp validation/src/mpi_hello /scratch/$USER/`
`sbatch validation/jobs/mpi-hello.sbatch` → output has `rank 0/24` … on **two distinct hostnames**. Result: ____

## 5. Container job
`ecr-login && sbatch validation/jobs/ecr-pull.sbatch` → `apptainer inspect` output present. Result: ____

## 6. Storage mount
`beegfs-ctl --listnodes --nodetype=meta && beegfs-ctl --listnodes --nodetype=storage`
→ 2 meta + 2 storage nodes. `touch /home/$USER/x` from a job; `ls` it on head. Result: ____

## 7. Storage throughput
`sbatch validation/jobs/beegfs-throughput.sbatch` → sum of 4 concurrent streams
meaningfully exceeds one stream run alone (striping works). Result: ____

## 8. Storage HA failover (the no-SPOF proof)
1. Start a long writer job: `srun -p compute bash -c 'dd if=/dev/zero of=/scratch/$USER/ha.dat bs=1M count=20000 conv=fsync'`
2. Mid-write, hard-stop kvm-node-11 (IPMI power off).
3. Expect: job completes; `beegfs-ctl --listtargets --nodetype=storage --state` shows
   the dead node's targets `Offline` but buddy group still serving (`needs-resync` on return).
4. Power node-11 back on; wait; state returns `Online/Good` (self-heal). Result: ____

## 9. Update drill (one-image model)
1. `wwctl container exec rocky9 -- dnf -y install htop` (auto-rebuilds image)
2. `scontrol reboot nextstate=resume kvm-node-8`
3. After reboot: `srun -w kvm-node-8 command -v htop` → `/usr/bin/htop`. Result: ____

## 10. Rebuild drill (node is cattle)
1. On kvm-node-8: `wipefs -a /dev/nvme0n1 && systemctl poweroff` (simulate disk loss)
2. Power on (PXE) — ignition recreates swap+scratch, node returns with **no manual steps**.
3. `sinfo` shows it `idle`. Result: ____
```

- [ ] **Step 5: Create `docs/runbooks/operations.md`**

```markdown
# Operations runbook — the §5.6 maintenance model

## Patch OS / add software to ALL compute nodes
    wwctl container exec rocky9 -- dnf -y update        # or install <pkg>
    scontrol reboot nextstate=resume ASAP kvm-node-[1,3-6,8],kvm-node-9
No per-node SSH, ever.

## Add a compute node (e.g. kvm-node-7 returns)
1. Get its PXE MAC (BIOS or watch `journalctl -u dnsmasq -f` during a PXE attempt).
2. Add a proposed row to `inventory/macs.csv`, commit.
3. `GATEWAY=<gw> ./scripts/ww-register-nodes.sh` (idempotent; or single `wwctl node add ...`).
4. Set BIOS to PXE-first, boot. Node appears in `sinfo`.
5. Add it to `NodeName=`/partitions in `ansible/roles/head/templates/slurm.conf.j2`,
   re-run `ansible-playbook site.yml --limit head`, `scontrol reconfigure`.

## Add a user
1. Append to `cluster_users` in `ansible/group_vars/all/main.yml`, commit.
2. `ansible-playbook site.yml` (creates on head+storage)
3. `wwctl container syncuser --write rocky9 && wwctl container build rocky9`
   (compute nodes pick it up on next reboot; until then `scontrol reboot nextstate=resume` as convenient)
4. `sacctmgr -i add user <name> Account=fiehnlab`

## Add storage capacity (no migration — spec §5.3)
1. Rack node, kickstart `provision/kickstart/storage-node.ks`, add to `[storage]` inventory + `beegfs_ids`.
2. `ansible-playbook site.yml --limit storage`
3. New targets join the pool; rebalance is optional (`beegfs-ctl --migrate` for old data).
   Buddy-mirror new targets in pairs: `beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage`.

## ECR token expired (pull failures: 401)
    ecr-login          # any user, on the head; token lives in BeeGFS $HOME
Optional per-user cron: `0 */8 * * * /usr/local/bin/ecr-login`

## Rebuild the head node (disaster)
1. Kickstart `provision/kickstart/head-kvm-node-12.ks`
2. Restore `/etc/munge/munge.key` + mariadb dump from backup (see below), or accept a new
   munge key (then rebuild image to distribute it).
3. `ansible-playbook site.yml --limit head` + `ww-build-image.sh` + `ww-register-nodes.sh`.

## Backups (head is the only stateful control machine)
    mysqldump slurm_acct_db | gzip > /mnt/beegfs/admin/backups/slurm_acct_db-$(date +%F).sql.gz
    cp -a /etc/munge/munge.key /mnt/beegfs/admin/backups/
(cron on head; /mnt/beegfs/admin is root-only)

## Security posture (accepted; revisit if subnet trust changes)
The compute image embeds `munge.key` + BeeGFS `connauthfile` and is served over
unauthenticated HTTP by Warewulf; known-MACs-only DHCP does not defeat MAC spoofing
on 192.168.5.0/24. Accepted on the lab-controlled subnet. Hardening path:
`secure: true` (Warewulf asset keys) in `warewulf.conf` + secrets via per-node overlays.
```

- [ ] **Step 6: Sanity-check the sbatch scripts parse as bash + commit**

```bash
for f in validation/jobs/*.sbatch; do bash -n "$f" || exit 1; done && echo OK
git add validation/ docs/runbooks/drills.md docs/runbooks/operations.md
git commit -m "feat(validation): drill jobs, mpi smoke source, operations runbook"
```

---

## Phase 1 — Hardware execution (human-in-the-loop; checkpoint with the operator before each task)

### Task 15: Execute preflight, capture inputs

**Files:**
- Modify: `docs/runbooks/preflight.md` (fill blanks)
- Modify: `ansible/group_vars/all/main.yml` (`cluster_gateway`, `cluster_dns`, `head_public_*`)
- Modify: `inventory/macs.csv` + `inventory/macs.md` (only if node-9 PXE NIC was wrong; regenerate via `scripts/extract-macs.sh` if `nodes.csv` changes)
- Modify: `provision/kickstart/*.ks` (FILL_ values)

- [ ] **Step 1:** Work through `docs/runbooks/preflight.md` sections A–F at the rack/iLO, filling every blank.
- [ ] **Step 2:** Copy captured values into `ansible/group_vars/all/main.yml` and the kickstart `FILL_` fields (gateway, DNS, root pubkey, storage 10G MACs, per-node IP/hostname).
- [ ] **Step 3: Verify nothing is left unfilled**

```bash
grep -rn "FILL_" provision/kickstart/ && echo "STILL UNFILLED" || echo OK
grep -n 'cluster_gateway: ""' ansible/group_vars/all/main.yml && echo "STILL UNFILLED" || echo OK
```

Expected: both `OK`.

- [ ] **Step 4: Commit**

```bash
git add docs/runbooks/preflight.md ansible/group_vars/all/main.yml provision/ inventory/
git commit -m "chore(preflight): captured gateway/dns/macs, cabling done, kickstarts filled"
```

### Task 16: Build the head node (kvm-node-12)

- [ ] **Step 1:** Write Rocky 9 minimal ISO to USB. Serve the kickstart from this workstation: `python3 -m http.server 8000` in the repo root.
- [ ] **Step 2:** Boot kvm-node-12 from USB; at the boot menu press Tab/`e` and append:
  `inst.ks=http://<workstation-ip>:8000/provision/kickstart/head-kvm-node-12.ks`
  Installer runs unattended and reboots.
- [ ] **Step 3: Verify SSH as root**

```bash
ssh root@192.168.5.31 'hostnamectl --static; df -h /var/lib/warewulf; ip -br addr'
```

Expected: `kvm-node-12`; `/var/lib/warewulf` ~697G xfs; eno2 = 192.168.5.31.

- [ ] **Step 4: Run the playbook (head only)**

```bash
cd ansible && ansible-playbook site.yml --limit head
```

Expected: `failed=0`.

- [ ] **Step 5: Verify all control-plane services**

```bash
ssh root@192.168.5.31 'systemctl is-active munge mariadb slurmdbd slurmctld warewulfd dnsmasq beegfs-mgmtd chronyd; sinfo'
```

Expected: every service `active`; `sinfo` lists partitions `compute*`, `mpi`, `bigmem` with all nodes `down`/`unk` (nothing booted yet — that's correct).

- [ ] **Step 6: Verify dnsmasq proxyDHCP is up (not a full DHCP server)**

```bash
ssh root@192.168.5.31 'ss -ulnp | grep -E ":(67|69)" ; ls /var/lib/tftpboot/undionly.kpxe'
```

Expected: dnsmasq listed on ports 67 and 69; `undionly.kpxe` present. No `dhcpd` process.

- [ ] **Step 7: Commit any drift fixes made during the run**

```bash
git add -A ansible/ && git commit -m "fix(ansible): head role corrections from first real run" || echo "nothing to fix — clean run"
```

### Task 17: Image, registration, smoke boot (kvm-node-8)

- [ ] **Step 1: Get this repo onto the head node** (it is the Warewulf + Ansible operator host from here on). The repo is private — pick one access path and record the choice in `docs/runbooks/operations.md`:

```bash
# option (a) — read-only deploy key on the head:
ssh root@192.168.5.31 'dnf -y install git && ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519 </dev/null; cat ~/.ssh/id_ed25519.pub'
# add the printed key under GitHub repo Settings -> Deploy keys (read-only), then:
ssh root@192.168.5.31 'git clone git@github.com:metabolomics-us/fiehnlab-slurm-cluster.git /root/cluster'

# option (b) — no GitHub access from the head; push from the workstation:
ssh root@192.168.5.31 'dnf -y install git && git init --bare /root/cluster.git && git clone /root/cluster.git /root/cluster'
git remote add head root@192.168.5.31:/root/cluster.git && git push head HEAD
# later "git pull" steps on the head then require a prior `git push head HEAD` from here
```

- [ ] **Step 2: Verify wwctl flag names against installed version, then build the image**

```bash
ssh root@192.168.5.31 'wwctl node set --help | grep -E "diskname|partname|fsname" | head'
ssh root@192.168.5.31 'cd /root/cluster && HEAD_IP=192.168.5.31 DNS="<cluster_dns values>" ./scripts/ww-build-image.sh'
```

Expected: build completes; last line `image 'rocky9' built`. If flags differ (see Task 5 note), fix script+tests, commit.

- [ ] **Step 3: Register the compute nodes**

```bash
ssh root@192.168.5.31 'cd /root/cluster && GATEWAY=<cluster_gateway> ./scripts/ww-register-nodes.sh && wwctl node list -a | head -40'
```

Expected: 7 nodes listed with correct IPs (`.20 .22 .23 .24 .25 .27 .28`), MACs, container `rocky9`.

- [ ] **Step 4: PXE-boot kvm-node-8** (BIOS already PXE-first from preflight). Watch:

```bash
ssh root@192.168.5.31 'journalctl -u dnsmasq -u warewulfd -f'
```

Expected: DHCPDISCOVER from `28:92:4a:d1:e2:c0` → fixed-address 192.168.5.27 → image + overlays served.

- [ ] **Step 5: Verify the §8 provisioning + auth/sched smoke**

```bash
ssh root@192.168.5.31 'sinfo -n kvm-node-8; srun -w kvm-node-8 -N1 hostname; sacct -X --format=JobID,JobName,State | tail -3'
ssh root@192.168.5.31 'ssh kvm-node-8 "free -h | grep -i swap; findmnt /scratch/local; slurmd -C"'
```

Expected: node `idle`; `srun` prints `kvm-node-8`; sacct shows `COMPLETED`; swap 16G active; `/scratch/local` mounted ext4 on nvme; note — beegfs-client and the three bind mounts **fail at this stage by design** (storage tier comes next task).

- [ ] **Step 6: Update RealMemory** with the `slurmd -C` value: edit `ansible/roles/head/templates/slurm.conf.j2` (`RealMemory=` for g7), re-run `ansible-playbook site.yml --limit head`, then `scontrol reconfigure`.

- [ ] **Step 7: Commit**

```bash
git add -A && git commit -m "feat(cluster): golden image built, compute nodes registered, node-8 smoke green"
```

### Task 18: Storage tier (kvm-node-10/11) + BeeGFS HA

- [ ] **Step 1:** Kickstart Rocky 9 on both storage nodes (per-node copies of `storage-node.ks` with their IP/hostname/10G-MAC, served as in Task 16). Verify: `ssh root@192.168.5.29 'ethtool $(ip -br route get 192.168.5.31 | grep -oP "dev \K\S+") | grep Speed'` → `10000Mb/s`; same for `.30`.
- [ ] **Step 2: Run the playbook**

```bash
cd ansible && ansible-playbook site.yml --limit storage
```

Expected: `failed=0`; meta+storage services active on both.

- [ ] **Step 3: Register services check from head**

```bash
ssh root@192.168.5.31 'beegfs-ctl --listnodes --nodetype=meta && beegfs-ctl --listnodes --nodetype=storage && beegfs-ctl --listtargets --nodetype=storage'
```

Expected: 2 meta nodes, 2 storage nodes, 2 targets (101, 201).

- [ ] **Step 4: Buddy mirroring (the HA step — order matters: no clients mounted yet)**

```bash
ssh root@192.168.5.31 '
  beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage &&
  beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=meta &&
  beegfs-ctl --mirrormd'
# restart metas via ansible — the head's root key is NOT authorized on the
# kickstarted storage nodes (only Warewulf-provisioned compute nodes trust it)
cd ansible && ansible storage -m ansible.builtin.systemd -a "name=beegfs-meta state=restarted"
```

Expected: one storage buddy group, one meta buddy group; `--mirrormd` reports root dir mirrored.

- [ ] **Step 5: Flip the gate and mount everywhere stateful**

Set `beegfs_storage_ready: true` in `ansible/group_vars/all/main.yml`, then:

```bash
cd ansible && ansible-playbook site.yml
```

Expected: `/mnt/beegfs` mounted on head + both storage nodes.

- [ ] **Step 6: Seed the shared trees + default striping with buddy mirror**

```bash
ssh root@192.168.5.31 '
  mkdir -p /mnt/beegfs/{home,scratch,opt-ohpc-pub,admin/backups} &&
  beegfs-ctl --setpattern --numtargets=2 --chunksize=512k --buddymirror /mnt/beegfs &&
  rsync -a /opt/ohpc/pub/ /mnt/beegfs/opt-ohpc-pub/ &&
  chmod 1777 /mnt/beegfs/scratch'
```

Then re-run `ansible-playbook site.yml --limit head` so the bind mounts (`/home`, `/scratch`, `/opt/ohpc/pub`) activate. Verify: `ssh root@192.168.5.31 'findmnt /home /scratch /opt/ohpc/pub'`.

- [ ] **Step 7: Reboot node-8; verify a compute node mounts everything**

```bash
ssh root@192.168.5.31 'scontrol reboot nextstate=resume kvm-node-8'
# after it returns idle:
ssh root@192.168.5.31 'ssh kvm-node-8 "findmnt /mnt/beegfs /home /scratch /opt/ohpc/pub && touch /scratch/smoke-$(date +%s)"'
ssh root@192.168.5.31 'ls -la /scratch/ | tail -3'
```

Expected: all four mounts present on node-8; file written from node-8 visible on head (§8 storage-mount check).

- [ ] **Step 8: Commit**

```bash
git add -A && git commit -m "feat(beegfs): buddy-mirrored HA filesystem live; shared /home /scratch /opt/ohpc/pub"
```

### Task 19: Full fleet boot, users, accounting

- [ ] **Step 1:** PXE-boot the remaining compute nodes (1, 3, 4, 5, 6, 9 — BIOS PXE-first from preflight). For node-9, confirm the dnsmasq journal shows the MAC you recorded; if a different MAC appears, fix `inventory/macs.csv`, re-run register script for node-9, re-boot.
- [ ] **Step 2: Verify the whole fleet**

```bash
ssh root@192.168.5.31 'sinfo -Nel'
```

Expected: 7 nodes `idle` across `compute`/`mpi`/`bigmem`; node-9 RealMemory ≈ 245000 (correct from its `slurmd -C` if needed, as in Task 17 Step 6).

- [ ] **Step 3:** Fill `cluster_users` in `ansible/group_vars/all/main.yml` (real names/uids/pubkeys, starting with admin), then:

```bash
cd ansible && ansible-playbook site.yml
ssh root@192.168.5.31 'cd /root/cluster && git pull && wwctl container syncuser --write rocky9 && wwctl container build rocky9'
ssh root@192.168.5.31 'scontrol reboot nextstate=resume ASAP kvm-node-[1,3-6,8],kvm-node-9'
```

- [ ] **Step 4: Accounting associations**

```bash
ssh root@192.168.5.31 'sacctmgr -i add cluster fiehnlab; sacctmgr -i add account fiehnlab Description="Fiehn lab"; sacctmgr -i add user admin Account=fiehnlab'
```

(Repeat the `add user` line per cluster user. `add cluster` may already exist from slurmctld registration — "Nothing new added" is fine.)

- [ ] **Step 5: Verify as a real user (not root)**

```bash
ssh admin@192.168.5.31 'id; df -h /home; srun -N1 hostname; sacct -X | tail -2'
```

Expected: uid 2001; `/home` on beegfs; job runs and is accounted.

- [ ] **Step 6: Commit**

```bash
git add -A && git commit -m "feat(cluster): fleet booted, users provisioned, accounting associations"
```

### Task 20: ECR + container workflow

- [ ] **Step 1:** Fill `ecr_account_id` + `ecr_region` in `ansible/group_vars/all/main.yml`; re-run `ansible-playbook site.yml --limit head`.
- [ ] **Step 2:** As a user on the head: `aws configure` (their access keys), then:

```bash
ssh admin@192.168.5.31 'ecr-login'
```

Expected: `ECR token refreshed ... (valid ~12h)`.

- [ ] **Step 3: Container drill (§8)**

```bash
ssh admin@192.168.5.31 'cd cluster && sbatch validation/jobs/ecr-pull.sbatch && sleep 90 && cat /scratch/$USER/ecr-pull-*.out'
```

Expected: `apptainer pull` succeeds from the lab's ECR; `apptainer inspect` prints labels.

- [ ] **Step 4: Commit**

```bash
git add -A && git commit -m "feat(containers): ECR auth wired; container job validated"
```

### Task 21: Full validation drills + results

- [ ] **Step 1:** Execute every drill in `docs/runbooks/drills.md` in order (1–10): array, MPI across 2 nodes, container, storage mount, throughput, **HA failover (hard-stop kvm-node-11 mid-write)**, update drill, rebuild drill. Paste actual output snippets into the `Result:` lines.
- [ ] **Step 2:** Any failure → stop, use superpowers:systematic-debugging, fix (in Ansible/scripts/templates — never hand-edit only the live node), re-run the drill.
- [ ] **Step 3: Commit the evidence**

```bash
git add docs/runbooks/drills.md && git commit -m "test(cluster): all §8 validation drills executed and recorded"
```

- [ ] **Step 4:** Update the spec status line to `Implemented (2026-MM-DD)` and ship the branch via `/gw:merge-it`.

---

## Self-review (done at plan-writing time)

- **Spec coverage:** provisioning (T9/12/17), one-image updates (T12 + drill 9), node roles §5.1 (T4/16/18 + register-script excludes), network/PXE §5.2 (T6/9/15), BeeGFS HA §5.3 (T10/11/18 + drill 8), Slurm §5.4 incl. partitions/cgroups/pmix/accounting (T7/8/19), containers §5.5 (T12/13/20), maintenance model §5.6 (`operations.md`), prerequisites §7 (T15 inputs table), validation §8 (T14/21, all ten layers), out-of-scope §9 respected (no control-plane HA, no enroot, no NAT build).
- **Known judgment calls, surfaced:** thin-on-disk deviation (top of plan, gated at T12); wwctl disk-flag names verified live at T17 Step 2; BeeGFS client-module source path verified at build; MPI stack served from shared `/opt/ohpc/pub` instead of baked into the image (matches OpenHPC architecture and the one-tree update model).
- **Type/name consistency:** image name `rocky9`, cluster `fiehnlab`, head `192.168.5.31`, vault vars `vault_slurmdbd_db_password`/`vault_beegfs_conn_auth`, gate var `beegfs_storage_ready` — used identically across tasks.
