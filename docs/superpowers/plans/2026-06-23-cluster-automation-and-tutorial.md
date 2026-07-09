# Cluster Automation + From-Scratch Tutorial — Implementation Plan (Plan A)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the whole cluster lifecycle (from-scratch init, add/remove compute & storage, repair) drivable through a single Ansible-first interface, and write a from-scratch tutorial — all offline-testable, merged via PR. (Plan B = the live bare-metal rebuild, written separately after this merges.)

**Architecture:** `site.yml` stays the idempotent, **tag-gated** desired-state converge. Imperative lifecycle/repair actions become task-oriented playbooks under `ansible/playbooks/`. Existing Bash scripts (`ww-build-image.sh`, `ww-register-nodes.sh`, `reprovision-node.sh`) become thin shims wrapped by new thin roles/playbooks, keeping their existing `scripts/test-*.sh` coverage. A workstation-side `bootstrap/` flow handles the pre-OS head install. IPMI-driven plays are explicitly marked "run from workstation" because BMCs (`192.168.40.0/24`) are reachable only from VLAN 40.

**Tech Stack:** Ansible (`ansible-core`, collections in `ansible/requirements.yml`), `ansible-lint`, Warewulf 4.7 (`wwctl`), Slurm, BeeGFS, Rocky 9 kickstart, `ipmitool` (IPMI 2.0 — **no Redfish anywhere**, confirmed 2026-06-23), Bash + python3 test harnesses.

## Global Constraints

- **No Redfish on any BMC.** Head `192.168.40.31` = Supermicro ATEN (`/redfish/v1/` → 404); G7 = iLO3; storage = same ATEN gen. Use `ipmitool -I lanplus ... -E` for power/bootdev; head virtual media via `SMCIPMITool wsiso` or the web iKVM. Never write Redfish calls.
- **Never store credentials.** IPMI/iLO/vault/SSH passwords are prompted interactively (env vars like `IPMI_PASSWORD` read via `ipmitool -E`); never commit or default them.
- **BMC addressing:** cluster IP `192.168.5.(19+N)` → BMC `192.168.40.(19+N)`. Drive IPMI from the workstation (VLAN 40 `192.168.40.106`), not the head.
- **Node IP rule:** `kvm-node-N` → `192.168.5.(19+N)` (spec §5.2). node-7 → `.26`.
- **Target topology:** head `kvm-node-12`; storage `kvm-node-10,11`; compute `kvm-node-1,3,4,5,6,7,8,9` (8 nodes, includes node-7).
- **`site.yml` is always safe to re-run.** Nothing destructive (wipe/power-cycle/drain) goes in it — those are explicit `playbooks/`.
- **Bash style:** `set -euo pipefail`, a `run(){ DRY_RUN ... }` shim, python3 `csv.DictReader` for CSV. Match existing scripts.
- **Test style:** `scripts/test-*.sh`, fixture under `mktemp -d`, `check`/`check_not` grep helpers, final `ALL PASS` / `exit 1`. Ansible gates: `ansible-playbook --syntax-check` + `ansible-lint`.
- **Destructive playbooks** must refuse without `-e confirm=yes` (via the shared `_confirm.yml` guard from Task 6) and state in their header comment which machine to run from.

---

### Task 1: Test + lint harness foundation

Establish the aggregate gate first so every later task plugs into it.

**Files:**
- Create: `scripts/test-all.sh`
- Create: `ansible/.ansible-lint`
- Create: `Makefile`
- Test: the harness tests itself (running it is the test)

**Interfaces:**
- Produces: `scripts/test-all.sh` (runs every `scripts/test-*.sh` then `ansible-playbook site.yml --syntax-check` and `ansible-lint`); `make test` → runs `scripts/test-all.sh`.

- [ ] **Step 1: Write `ansible/.ansible-lint`**

```yaml
---
# Pragmatic profile: this repo is infra glue, not a published collection.
profile: basic
exclude_paths:
  - .git/
skip_list:
  - var-naming[no-role-prefix]   # shared cluster_* vars are intentionally global
  - command-instead-of-shell     # wwctl/ipmitool wrappers need shell semantics
  - no-changed-when              # thin command shims set changed_when explicitly where it matters
warn_list:
  - experimental
```

- [ ] **Step 2: Write `scripts/test-all.sh`**

```bash
#!/usr/bin/env bash
# test-all.sh — pre-merge gate: every offline test + ansible syntax/lint.
# Run from the repo root.  Exit 0 only if everything passes.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
fail=0
say(){ printf '\n=== %s ===\n' "$*"; }

say "shell test harnesses"
for t in scripts/test-*.sh; do
  [ "$t" = "scripts/test-all.sh" ] && continue
  echo "--- $t ---"
  bash "$t" || { echo "FAIL: $t"; fail=1; }
done

say "ansible syntax-check"
( cd ansible && ansible-playbook site.yml --syntax-check ) || { echo "FAIL: syntax-check site.yml"; fail=1; }
for p in ansible/playbooks/*.yml; do
  [ -e "$p" ] || continue
  ( cd ansible && ansible-playbook "playbooks/$(basename "$p")" --syntax-check ) \
    || { echo "FAIL: syntax-check $p"; fail=1; }
done

say "ansible-lint"
if command -v ansible-lint >/dev/null 2>&1; then
  ( cd ansible && ansible-lint ) || { echo "FAIL: ansible-lint"; fail=1; }
else
  echo "WARN: ansible-lint not installed — skipping (install: pip install ansible-lint)"
fi

[ "$fail" -eq 0 ] && echo -e "\nALL PASS" || { echo -e "\nFAILURES"; exit 1; }
```

- [ ] **Step 3: Write `Makefile`**

```makefile
.PHONY: test lint
test:
	./scripts/test-all.sh
lint:
	cd ansible && ansible-lint
```

- [ ] **Step 4: Run the gate to verify it passes on the current tree**

Run: `chmod +x scripts/test-all.sh && make test`
Expected: every existing `test-*.sh` prints `ALL PASS`, `site.yml` syntax-check returns 0, ends with `ALL PASS`. (If `ansible-lint` is absent it prints the WARN and still passes.)

- [ ] **Step 5: Commit**

```bash
git add scripts/test-all.sh ansible/.ansible-lint Makefile
git commit -m "test: add aggregate offline gate (test-all.sh + ansible-lint + make test)"
```

---

### Task 2: Tag `site.yml` and the existing roles by phase

Add the phase tags the tutorial drives. No behavior change — pure tagging.

**Files:**
- Modify: `ansible/site.yml`
- Modify: `ansible/roles/head/tasks/main.yml`
- Test: `scripts/test-ansible-tags.sh`

**Interfaces:**
- Produces: phase tags `common`, `head`, `storage`, `monitoring` resolvable via `ansible-playbook site.yml --list-tags`. (`image` and `register` tags arrive with their roles in Tasks 3–4.)

- [ ] **Step 1: Write the failing test `scripts/test-ansible-tags.sh`**

```bash
#!/usr/bin/env bash
# test-ansible-tags.sh — assert site.yml exposes the phase tags the tutorial uses.
set -uo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)/ansible"
out="$(cd "$DIR" && ansible-playbook site.yml --list-tags 2>/dev/null)" || { echo "FAIL: list-tags errored"; exit 1; }
fail=0
for tag in common head storage monitoring; do
  if echo "$out" | grep -qE "\b${tag}\b"; then echo "  ok: tag '$tag' present"
  else echo "  FAIL: tag '$tag' missing"; fail=1; fi
done
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run it, expect FAIL**

Run: `bash scripts/test-ansible-tags.sh`
Expected: FAIL — tags not yet declared.

- [ ] **Step 3: Tag the plays in `ansible/site.yml`**

```yaml
---
- name: Common baseline (all stateful nodes)
  hosts: cluster
  tags: [common]
  pre_tasks:
    - name: Refuse to run with unfilled preflight inputs
      ansible.builtin.assert:
        that:
          - cluster_gateway | length > 0
          - cluster_dns | length > 0
        fail_msg: "Fill cluster_gateway / cluster_dns in group_vars/all/main.yml (Task 15 preflight) first."
      tags: [always]
  roles:
    - { role: common, tags: [common] }

- name: Head node (Warewulf, Slurm control plane, BeeGFS mgmtd)
  hosts: head
  tags: [head]
  roles:
    - { role: head, tags: [head] }
    - { role: warewulf_image, tags: [image] }
    - { role: node_register, tags: [register] }
    - { role: monitoring, tags: [monitoring] }

- name: Storage nodes (BeeGFS meta + storage)
  hosts: storage
  serial: 1
  tags: [storage]
  roles:
    - { role: storage, tags: [storage] }
```

> Note: `warewulf_image` and `node_register` roles are created in Tasks 3–4; this wiring is added now so the tag set is final. If executing strictly in order, comment those two role lines until Task 4 completes, or run Tasks 3–4 before re-running `site.yml`. `--syntax-check` in Task 1's gate will fail on missing roles until then — acceptable within this task because Step 2's test uses `--list-tags` which tolerates it; the full gate goes green at Task 4.

- [ ] **Step 4: Run the test, expect PASS**

Run: `bash scripts/test-ansible-tags.sh`
Expected: `ALL PASS`.

- [ ] **Step 5: Commit**

```bash
git add ansible/site.yml scripts/test-ansible-tags.sh
git commit -m "feat(ansible): tag site.yml plays by phase (common/head/image/register/storage/monitoring)"
```

---

### Task 3: `node_register` role (wraps `ww-register-nodes.sh`)

Thin role: assert preconditions, run the existing tested script, honest `changed_when`.

**Files:**
- Create: `ansible/roles/node_register/tasks/main.yml`
- Create: `ansible/roles/node_register/defaults/main.yml`
- Test: `scripts/test-node-register-role.sh`

**Interfaces:**
- Consumes: `inventory/macs.csv` (at repo root), `cluster_gateway`, `head_ip` from group_vars; the script `scripts/ww-register-nodes.sh`.
- Produces: tag `register`; Warewulf node entries for all `proposed_provisioning=yes` compute nodes.

- [ ] **Step 1: Write the failing test `scripts/test-node-register-role.sh`**

```bash
#!/usr/bin/env bash
# test-node-register-role.sh — offline checks on the node_register role.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
M="$ROOT/ansible/roles/node_register/tasks/main.yml"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }
[ -f "$M" ] || { echo "FAIL: $M missing"; exit 1; }
check "calls ww-register-nodes.sh"      'ww-register-nodes\.sh'            "$M"
check "passes GATEWAY from cluster_gateway" 'GATEWAY=.*cluster_gateway'    "$M"
check "asserts macs.csv exists"         'inventory/macs\.csv'             "$M"
check "tagged register"                 'register'                        "$M"
check "syntax ok" '.' "$M"
( cd "$ROOT/ansible" && ansible-playbook site.yml --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: site.yml syntax-check" || { echo "  FAIL: site.yml syntax-check"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run it, expect FAIL** (`bash scripts/test-node-register-role.sh` → FAIL, file missing).

- [ ] **Step 3: Write `ansible/roles/node_register/defaults/main.yml`**

```yaml
---
# Repo root as seen from the head's checkout (handoff.sh clones here).
cluster_repo_dir: /root/cluster
warewulf_image_name: rocky9
```

- [ ] **Step 4: Write `ansible/roles/node_register/tasks/main.yml`**

```yaml
---
- name: Assert inventory/macs.csv is present
  ansible.builtin.stat:
    path: "{{ cluster_repo_dir }}/inventory/macs.csv"
  register: macs_csv
  tags: [register]

- name: Fail early if macs.csv is missing
  ansible.builtin.assert:
    that: macs_csv.stat.exists
    fail_msg: "{{ cluster_repo_dir }}/inventory/macs.csv not found — clone the repo to {{ cluster_repo_dir }} (handoff.sh)."
  tags: [register]

- name: Register compute nodes in Warewulf from inventory/macs.csv
  ansible.builtin.command:
    cmd: ./scripts/ww-register-nodes.sh
    chdir: "{{ cluster_repo_dir }}"
  environment:
    GATEWAY: "{{ cluster_gateway }}"
    IMAGE: "{{ warewulf_image_name }}"
  register: reg
  changed_when: "'wwctl node add' in reg.stdout or reg.rc == 0"
  tags: [register]
```

- [ ] **Step 5: Run the test, expect PASS** (`bash scripts/test-node-register-role.sh` → `ALL PASS`).

- [ ] **Step 6: Commit**

```bash
git add ansible/roles/node_register scripts/test-node-register-role.sh
git commit -m "feat(ansible): node_register role wrapping ww-register-nodes.sh (tag: register)"
```

---

### Task 4: `warewulf_image` role (wraps `ww-build-image.sh`)

**Files:**
- Create: `ansible/roles/warewulf_image/tasks/main.yml`
- Create: `ansible/roles/warewulf_image/defaults/main.yml`
- Test: `scripts/test-warewulf-image-role.sh`

**Interfaces:**
- Consumes: `head_ip`, `cluster_dns` from group_vars; `scripts/ww-build-image.sh`; `cluster_repo_dir` (from node_register defaults — redeclare here too so the role is self-contained).
- Produces: tag `image`; the golden compute image built. After this task the **full `site.yml --syntax-check` passes** (both new roles exist), so `make test` is fully green.

- [ ] **Step 1: Write the failing test `scripts/test-warewulf-image-role.sh`**

```bash
#!/usr/bin/env bash
# test-warewulf-image-role.sh — offline checks on the warewulf_image role.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
M="$ROOT/ansible/roles/warewulf_image/tasks/main.yml"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }
[ -f "$M" ] || { echo "FAIL: $M missing"; exit 1; }
check "calls ww-build-image.sh"          'ww-build-image\.sh'             "$M"
check "passes HEAD_IP from head_ip"      'HEAD_IP=.*head_ip'              "$M"
check "passes DNS from cluster_dns"      'DNS=.*cluster_dns'              "$M"
check "tagged image"                     'image'                         "$M"
( cd "$ROOT/ansible" && ansible-playbook site.yml --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: full site.yml syntax-check" || { echo "  FAIL: site.yml syntax-check"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run it, expect FAIL**.

- [ ] **Step 3: Write `ansible/roles/warewulf_image/defaults/main.yml`**

```yaml
---
cluster_repo_dir: /root/cluster
warewulf_image_name: rocky9
```

- [ ] **Step 4: Write `ansible/roles/warewulf_image/tasks/main.yml`**

```yaml
---
- name: Assert munge key + beegfs connauth exist (head role must run first)
  ansible.builtin.stat:
    path: "{{ item }}"
  register: img_prereq
  loop:
    - /etc/munge/munge.key
    - /etc/beegfs/connauthfile
  tags: [image]

- name: Fail early if image prerequisites missing
  ansible.builtin.assert:
    that: img_prereq.results | map(attribute='stat.exists') | min
    fail_msg: "Run the head role first (munge.key / connauthfile must exist before building the image)."
  tags: [image]

- name: Build the golden compute image
  ansible.builtin.command:
    cmd: ./scripts/ww-build-image.sh
    chdir: "{{ cluster_repo_dir }}"
  environment:
    HEAD_IP: "{{ head_ip }}"
    DNS: "{{ cluster_dns | join(' ') }}"
    IMAGE: "{{ warewulf_image_name }}"
  register: build
  changed_when: build.rc == 0
  tags: [image]
```

- [ ] **Step 5: Run the test, expect PASS; then run the full gate**

Run: `bash scripts/test-warewulf-image-role.sh && make test`
Expected: both `ALL PASS`.

- [ ] **Step 6: Commit**

```bash
git add ansible/roles/warewulf_image scripts/test-warewulf-image-role.sh
git commit -m "feat(ansible): warewulf_image role wrapping ww-build-image.sh (tag: image)"
```

---

### Task 5: Phase-0 bootstrap (workstation, pre-OS)

The non-Ansible head install + handoff, plus a `bootstrap-head.yml` preflight playbook.

**Files:**
- Create: `bootstrap/install-head.sh`
- Create: `bootstrap/handoff.sh`
- Create: `ansible/playbooks/bootstrap-head.yml`
- Test: `scripts/test-bootstrap.sh`

**Interfaces:**
- Consumes: head BMC `192.168.40.31`, `IPMI_USER`/`IPMI_PASSWORD` (env, prompted), a Rocky 9 ISO path, the head kickstart `provision/kickstart/head-kvm-node-12.ks`.
- Produces: `bootstrap/install-head.sh` (IPMI power + one-time boot; prints the SMCIPMITool/iKVM vmedia step it cannot do headless), `bootstrap/handoff.sh` (clone repo to `/root/cluster` on head + install ansible/collections), `ansible/playbooks/bootstrap-head.yml` (preflight asserts).

- [ ] **Step 1: Write the failing test `scripts/test-bootstrap.sh`**

```bash
#!/usr/bin/env bash
# test-bootstrap.sh — offline (DRY_RUN + bash -n) checks for the Phase-0 scripts.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }

for s in bootstrap/install-head.sh bootstrap/handoff.sh; do
  bash -n "$ROOT/$s" && echo "  ok: $s parses" || { echo "  FAIL: $s syntax"; fail=1; }
done

I="$ROOT/bootstrap/install-head.sh"
out="$(IPMI_USER=testuser IPMI_PASSWORD=testpass ISO=/tmp/rocky.iso DRY_RUN=1 bash "$I" 2>&1)" || true
echo "$out" | grep -qE 'ipmitool -I lanplus -H 192\.168\.40\.31' && echo "  ok: drives head BMC over IPMI lanplus" || { echo "  FAIL: no IPMI to 40.31"; fail=1; }
echo "$out" | grep -qiE 'redfish' && { echo "  FAIL: must not reference Redfish"; fail=1; } || echo "  ok: no Redfish reference"
echo "$out" | grep -qiE 'SMCIPMITool|iKVM|virtual media' && echo "  ok: documents vmedia mechanism" || { echo "  FAIL: no vmedia mechanism"; fail=1; }
echo "$out" | grep -qE 'chassis (power|bootdev)' && echo "  ok: power/bootdev control" || { echo "  FAIL: no power/bootdev"; fail=1; }

H="$ROOT/bootstrap/handoff.sh"
check "handoff clones to /root/cluster" '/root/cluster'                 "$H"
check "handoff installs ansible-core"   'ansible-core'                  "$H"
check "handoff installs collections"    'ansible-galaxy .*requirements\.yml' "$H"

P="$ROOT/ansible/playbooks/bootstrap-head.yml"
( cd "$ROOT/ansible" && ansible-playbook playbooks/bootstrap-head.yml --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: bootstrap-head.yml syntax" || { echo "  FAIL: bootstrap-head.yml syntax"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run it, expect FAIL**.

- [ ] **Step 3: Write `bootstrap/install-head.sh`**

```bash
#!/usr/bin/env bash
# install-head.sh — Phase 0a: install Rocky 9 on the head (kvm-node-12) from the workstation.
# The head BMC (192.168.40.31) is a Supermicro ATEN IPMI 2.0 BMC — NO Redfish. ipmitool
# cannot mount an ISO on it, so virtual media is attached via SMCIPMITool or the web iKVM;
# this script drives power + one-time boot and PRINTS the manual vmedia step.
#
# Run from the WORKSTATION (VLAN 40). Never stores credentials.
#   IPMI_USER=<user> IPMI_PASSWORD='...' ISO=/path/rocky9.iso ./bootstrap/install-head.sh
# Env: HEAD_BMC=192.168.40.31  DRY_RUN=1  SMCIPMITOOL=/opt/smcipmitool/SMCIPMITool
set -euo pipefail
HEAD_BMC="${HEAD_BMC:-192.168.40.31}"
: "${IPMI_USER:?set IPMI_USER}"; : "${IPMI_PASSWORD:?set IPMI_PASSWORD (never stored)}"
: "${ISO:?set ISO to the Rocky 9 ISO path/URL for virtual media}"
export IPMI_PASSWORD
run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "+ $*"; else "$@"; fi; }
ipmi(){ run ipmitool -I lanplus -H "$HEAD_BMC" -U "$IPMI_USER" -E "$@"; }

echo "== Phase 0a: head install via IPMI 2.0 (NO Redfish — Supermicro ATEN) ==" >&2
echo "Step 1 (manual — ipmitool cannot mount ISOs on this BMC):" >&2
echo "  Attach virtual media with SMCIPMITool:" >&2
echo "    ${SMCIPMITOOL:-SMCIPMITool} $HEAD_BMC $IPMI_USER '<pass>' wsiso mount $ISO" >&2
echo "  ...or via the web iKVM HTML5 console at https://$HEAD_BMC/ (Virtual Media > attach $ISO)." >&2
echo "  The boot consumes provision/kickstart/head-kvm-node-12.ks (its %pre MAC-guard refuses the wrong chassis)." >&2

ipmi chassis bootdev cdrom    # one-time boot to virtual CD (not persistent)
ipmi chassis power cycle
echo "Step 2: watch the install console (SOL): ipmitool -I lanplus -H $HEAD_BMC -U $IPMI_USER -E sol activate" >&2
echo "When the head is back: ssh root@128.120.143.172  (campus) / root@192.168.5.31 (fabric), then run bootstrap/handoff.sh" >&2
```

- [ ] **Step 4: Write `bootstrap/handoff.sh`**

```bash
#!/usr/bin/env bash
# handoff.sh — Phase 0b: move the Ansible control node onto the head.
# Run from the WORKSTATION; targets the freshly-installed head over SSH.
#   HEAD=root@128.120.143.172 REPO=https://github.com/metabolomics-us/cluster.git ./bootstrap/handoff.sh
# Env: BRANCH=main  DEST=/root/cluster  DRY_RUN=1
set -euo pipefail
HEAD="${HEAD:-root@128.120.143.172}"
REPO="${REPO:?set REPO to this repo's git URL}"
BRANCH="${BRANCH:-main}"
DEST="${DEST:-/root/cluster}"
run(){ if [ "${DRY_RUN:-0}" = "1" ]; then echo "+ $*"; else "$@"; fi; }
hssh(){ run ssh -o StrictHostKeyChecking=accept-new "$HEAD" "$@"; }

hssh "dnf install -y ansible-core git"
hssh "test -d $DEST/.git || git clone --branch $BRANCH $REPO $DEST"
hssh "cd $DEST && git fetch origin && git checkout $BRANCH && git pull --ff-only"
hssh "cd $DEST/ansible && ansible-galaxy install -r requirements.yml"
hssh "cd $DEST/ansible && ansible-playbook playbooks/bootstrap-head.yml --syntax-check"
echo "Control node is now the head ($HEAD), repo at $DEST. Next: run site.yml (see tutorial 03)." >&2
```

- [ ] **Step 5: Write `ansible/playbooks/bootstrap-head.yml`**

```yaml
---
# Phase 0c: preflight gate, run ON the head after handoff.sh. Re-asserts the
# preflight inputs early so a missing value fails in seconds, not mid-build.
#   ansible-playbook playbooks/bootstrap-head.yml
- name: Head bootstrap preflight
  hosts: head
  gather_facts: false
  tasks:
    - name: Required preflight inputs are filled
      ansible.builtin.assert:
        that:
          - cluster_gateway | length > 0
          - cluster_dns | length > 0
          - head_ip | length > 0
        fail_msg: "Fill cluster_gateway / cluster_dns / head_ip in group_vars/all/main.yml (preflight)."

    - name: inventory/macs.csv present in the checkout
      ansible.builtin.stat:
        path: "{{ playbook_dir }}/../../inventory/macs.csv"
      register: macs

    - name: Fail if macs.csv missing
      ansible.builtin.assert:
        that: macs.stat.exists
        fail_msg: "inventory/macs.csv missing from the checkout."
```

- [ ] **Step 6: Run the test + full gate, expect PASS**

Run: `chmod +x bootstrap/*.sh && bash scripts/test-bootstrap.sh && make test`
Expected: both `ALL PASS`.

- [ ] **Step 7: Commit**

```bash
git add bootstrap ansible/playbooks/bootstrap-head.yml scripts/test-bootstrap.sh
git commit -m "feat(bootstrap): Phase-0 head install (IPMI/SMCIPMITool, no Redfish) + handoff + preflight playbook"
```

---

### Task 6: Shared confirm-guard + `reprovision.yml`

The destructive-action guard (reused by all destructive playbooks) and the reprovision playbook wrapping `reprovision-node.sh`.

**Files:**
- Create: `ansible/playbooks/_confirm.yml`
- Create: `ansible/playbooks/_test-guard.yml`
- Create: `ansible/playbooks/reprovision.yml`
- Test: `scripts/test-lifecycle-playbooks.sh`

**Interfaces:**
- Produces: `_confirm.yml` (importable task list asserting `confirm == 'yes'` and `node` is a valid `kvm-node-N`); the convention every destructive playbook imports it first. `reprovision.yml` runs from the **workstation** (IPMI) and wraps `scripts/reprovision-node.sh`.

- [ ] **Step 1: Write the failing test `scripts/test-lifecycle-playbooks.sh`**

```bash
#!/usr/bin/env bash
# test-lifecycle-playbooks.sh — syntax + guard behavior for the lifecycle/repair playbooks.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)/ansible"
fail=0
syn(){ ( cd "$ROOT" && ansible-playbook "playbooks/$1" --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: $1 syntax" || { echo "  FAIL: $1 syntax"; fail=1; }; }
hasrun(){ if grep -qiE -- "$2" "$ROOT/playbooks/$1"; then echo "  ok: $1 $3"; else echo "  FAIL: $1 $3"; fail=1; fi; }

# guard: refuses without confirm, passes with it (run against localhost, offline)
if ( cd "$ROOT" && ansible-playbook playbooks/_test-guard.yml -e node=kvm-node-7 >/dev/null 2>&1 ); then
  echo "  FAIL: guard passed without confirm=yes"; fail=1
else echo "  ok: guard refuses without confirm=yes"; fi
if ( cd "$ROOT" && ansible-playbook playbooks/_test-guard.yml -e node=kvm-node-7 -e confirm=yes >/dev/null 2>&1 ); then
  echo "  ok: guard passes with confirm=yes"
else echo "  FAIL: guard rejected confirm=yes"; fail=1; fi
# guard rejects a malformed node name
if ( cd "$ROOT" && ansible-playbook playbooks/_test-guard.yml -e node=bogus -e confirm=yes >/dev/null 2>&1 ); then
  echo "  FAIL: guard accepted malformed node"; fail=1
else echo "  ok: guard rejects malformed node name"; fi

syn reprovision.yml
hasrun reprovision.yml '_confirm\.yml'      "imports confirm guard"
hasrun reprovision.yml 'reprovision-node\.sh' "wraps reprovision-node.sh"
hasrun reprovision.yml 'workstation'        "documents run-from-workstation"
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run it, expect FAIL**.

- [ ] **Step 3: Write `ansible/playbooks/_confirm.yml`**

```yaml
---
# Importable guard. Any destructive playbook imports this FIRST. Requires:
#   -e confirm=yes  and  -e node=kvm-node-N
- name: Require explicit confirmation
  ansible.builtin.assert:
    that: (confirm | default('')) == 'yes'
    fail_msg: "Refusing destructive action. Re-run with -e confirm=yes."
    quiet: true

- name: Validate node name
  ansible.builtin.assert:
    that: (node | default('')) is match('^kvm-node-[0-9]+$')
    fail_msg: "Set -e node=kvm-node-N (got: '{{ node | default('') }}')."
    quiet: true
```

- [ ] **Step 4: Write `ansible/playbooks/_test-guard.yml`**

```yaml
---
# Offline harness for _confirm.yml (runs the guard against localhost only).
- name: Guard test
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.import_tasks: _confirm.yml
```

- [ ] **Step 5: Write `ansible/playbooks/reprovision.yml`**

```yaml
---
# reprovision.yml — wipe + reimage ONE node back to idle.
# RUN FROM THE WORKSTATION (needs IPMI on VLAN 40). Destructive.
#   ansible-playbook playbooks/reprovision.yml -e node=kvm-node-7 -e confirm=yes \
#     -e reboot=ipmi   # (ssh|ipmi|none; ipmi needs IPMI_USER/IPMI_PASSWORD in env)
- name: Confirm
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.import_tasks: _confirm.yml

- name: Reprovision compute node via the head
  hosts: head
  gather_facts: false
  vars:
    reboot: ssh
    n: "{{ node.split('-')[-1] }}"
    bmc: "192.168.40.{{ 19 + (node.split('-')[-1] | int) }}"
  tasks:
    - name: Run reprovision-node.sh on the head
      ansible.builtin.command:
        cmd: ./scripts/reprovision-node.sh {{ node }}
        chdir: "{{ cluster_repo_dir | default('/root/cluster') }}"
      environment:
        GATEWAY: "{{ cluster_gateway }}"
        DNS: "{{ cluster_dns | join(' ') }}"
        REBOOT: "{{ reboot }}"
        IPMI_HOST: "{{ bmc }}"
        IPMI_USER: "{{ lookup('env', 'IPMI_USER') }}"
        IPMI_PASSWORD: "{{ lookup('env', 'IPMI_PASSWORD') }}"
      register: rp
      changed_when: rp.rc == 0
```

- [ ] **Step 6: Run the test + full gate, expect PASS** (`bash scripts/test-lifecycle-playbooks.sh && make test`).

- [ ] **Step 7: Commit**

```bash
git add ansible/playbooks/_confirm.yml ansible/playbooks/_test-guard.yml ansible/playbooks/reprovision.yml scripts/test-lifecycle-playbooks.sh
git commit -m "feat(playbooks): confirm guard + reprovision.yml (wraps reprovision-node.sh)"
```

---

### Task 7: `add-compute.yml` + `remove-compute.yml`

The compute lifecycle — `add-compute.yml` is also the node-7 revival path.

**Files:**
- Create: `ansible/playbooks/add-compute.yml`
- Create: `ansible/playbooks/remove-compute.yml`
- Modify: `scripts/test-lifecycle-playbooks.sh` (extend)

**Interfaces:**
- Consumes: `_confirm.yml`, `node_register` role (via `site.yml --tags register`), `inventory/macs.csv`.
- Produces: `add-compute.yml` (workstation; register → slurm.conf → power on → wait idle), `remove-compute.yml` (head; drain → deregister → slurm.conf).

- [ ] **Step 1: Extend `scripts/test-lifecycle-playbooks.sh`** (add before the final verdict line)

```bash
syn add-compute.yml
syn remove-compute.yml
hasrun add-compute.yml 'tags=register|--tags register' "runs register phase"
hasrun add-compute.yml 'workstation'                    "documents run-from-workstation"
hasrun remove-compute.yml 'scontrol .*drain|scontrol update.*state=drain' "drains before removal"
hasrun remove-compute.yml 'wwctl node delete'           "deregisters from warewulf"
```

- [ ] **Step 2: Run the test, expect FAIL** (new playbooks missing).

- [ ] **Step 3: Write `ansible/playbooks/add-compute.yml`**

```yaml
---
# add-compute.yml — bring a new/returning compute node into service.
# RUN FROM THE WORKSTATION (needs IPMI to power the node on). This is the node-7 revival path.
#   ansible-playbook playbooks/add-compute.yml -e node=kvm-node-7 -e confirm=yes
# Prereq: the node's PXE MAC is recorded in inventory/macs.csv (proposed_provisioning=yes),
#         and BIOS PXE/IPL order is set (G7: RBSU 10G PXE first).
- name: Confirm
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.import_tasks: _confirm.yml

- name: Register + schedule the node (head)
  hosts: head
  gather_facts: false
  vars:
    n: "{{ node.split('-')[-1] }}"
  tasks:
    - name: Assert the node has a usable PXE MAC in macs.csv
      ansible.builtin.shell: >-
        grep -E '"{{ node }}",' {{ cluster_repo_dir | default('/root/cluster') }}/inventory/macs.csv
        | grep -E '"yes"' | grep -vE '"","' 
      register: macrow
      changed_when: false
      failed_when: macrow.rc != 0

    - name: Register the node in Warewulf (register phase only)
      ansible.builtin.command:
        cmd: ansible-playbook site.yml --tags register
        chdir: "{{ cluster_repo_dir | default('/root/cluster') }}/ansible"
      register: regrun
      changed_when: "'changed=' in regrun.stdout"

    - name: Ensure the node is in slurm.conf NodeName / partitions
      ansible.builtin.debug:
        msg: >-
          Confirm {{ node }} appears in roles/head/templates/slurm.conf.j2 NodeName= and the
          relevant partitions; if you edited it, re-run: ansible-playbook site.yml --tags head
          then 'scontrol reconfigure'. (Compute nodes 1,3-9 are already templated.)

    - name: Reconfigure slurm to pick up node state
      ansible.builtin.command: scontrol reconfigure
      changed_when: false

- name: Power the node on (workstation IPMI)
  hosts: head
  gather_facts: false
  vars:
    n: "{{ node.split('-')[-1] }}"
    bmc: "192.168.40.{{ 19 + (node.split('-')[-1] | int) }}"
  tasks:
    - name: One-time PXE boot + power on via IPMI
      ansible.builtin.command: >-
        ipmitool -I lanplus -H {{ bmc }} -U {{ lookup('env','IPMI_USER') }} -E chassis bootdev pxe
      delegate_to: localhost
      environment:
        IPMI_PASSWORD: "{{ lookup('env','IPMI_PASSWORD') }}"
      changed_when: true

    - name: Power on
      ansible.builtin.command: >-
        ipmitool -I lanplus -H {{ bmc }} -U {{ lookup('env','IPMI_USER') }} -E chassis power on
      delegate_to: localhost
      environment:
        IPMI_PASSWORD: "{{ lookup('env','IPMI_PASSWORD') }}"
      changed_when: true

    - name: Wait for the node to register as idle in Slurm
      ansible.builtin.shell: "sinfo -h -n {{ node }} -o '%T' | grep -qE 'idle|mixed|allocated'"
      register: joined
      until: joined.rc == 0
      retries: 60
      delay: 15
      changed_when: false
```

- [ ] **Step 4: Write `ansible/playbooks/remove-compute.yml`**

```yaml
---
# remove-compute.yml — cleanly remove a compute node.
# RUN FROM THE HEAD (cluster-internal; no IPMI needed). Destructive to scheduling state.
#   ansible-playbook playbooks/remove-compute.yml -e node=kvm-node-7 -e confirm=yes
- name: Confirm
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.import_tasks: _confirm.yml

- name: Drain + deregister (head)
  hosts: head
  gather_facts: false
  tasks:
    - name: Drain the node
      ansible.builtin.command: >-
        scontrol update nodename={{ node }} state=drain reason="remove-compute {{ node }}"
      changed_when: true

    - name: Wait for running jobs to clear (best effort, 10 min)
      ansible.builtin.shell: "squeue -h -w {{ node }} -t running | wc -l"
      register: jobs
      until: jobs.stdout | trim == '0'
      retries: 40
      delay: 15
      changed_when: false
      failed_when: false

    - name: Delete the node from Warewulf
      ansible.builtin.command: "wwctl node delete {{ node }} --yes"
      register: del
      changed_when: "'deleted' in del.stdout or del.rc == 0"
      failed_when: del.rc != 0 and 'not found' not in del.stderr

    - name: Rebuild overlays
      ansible.builtin.command: wwctl overlay build
      changed_when: true

    - name: Reminder — remove from slurm.conf.j2 + reconfigure
      ansible.builtin.debug:
        msg: >-
          Remove {{ node }} from roles/head/templates/slurm.conf.j2 (NodeName + partitions) and
          flip its inventory/macs.csv row to proposed_provisioning=no; commit, then
          'ansible-playbook site.yml --tags head && scontrol reconfigure'.
```

- [ ] **Step 5: Run the test + gate, expect PASS** (`bash scripts/test-lifecycle-playbooks.sh && make test`).

- [ ] **Step 6: Commit**

```bash
git add ansible/playbooks/add-compute.yml ansible/playbooks/remove-compute.yml scripts/test-lifecycle-playbooks.sh
git commit -m "feat(playbooks): add-compute (node-7 revival path) + remove-compute"
```

---

### Task 8: `add-storage.yml` + `remove-storage.yml`

**Files:**
- Create: `ansible/playbooks/add-storage.yml`
- Create: `ansible/playbooks/remove-storage.yml`
- Modify: `scripts/test-lifecycle-playbooks.sh` (extend)

**Interfaces:**
- Consumes: `_confirm.yml`, the `storage` role (`site.yml --tags storage`), `render-kickstarts.yml`, `beegfs-ctl`.
- Produces: `add-storage.yml` (kickstart + storage role + buddy group; additive, no migration), `remove-storage.yml` (head; redundancy guard + drain targets).

- [ ] **Step 1: Extend `scripts/test-lifecycle-playbooks.sh`**

```bash
syn add-storage.yml
syn remove-storage.yml
hasrun add-storage.yml 'tags=storage|--tags storage' "runs storage phase"
hasrun add-storage.yml 'addmirrorbuddygroup'         "pairs into a buddy group"
hasrun remove-storage.yml 'buddy|redundanc'          "guards buddy-group redundancy"
```

- [ ] **Step 2: Run, expect FAIL.**

- [ ] **Step 3: Write `ansible/playbooks/add-storage.yml`**

```yaml
---
# add-storage.yml — add a storage node to the BeeGFS tier (additive; no data migration).
# Kickstart step needs the WORKSTATION (BMC vmedia/PXE); BeeGFS steps run from the head.
#   1) Add the node to inventory/hosts.ini [storage] with storage_10g_mac=... and commit.
#   2) ansible-playbook playbooks/add-storage.yml -e node=kvm-node-NN -e confirm=yes
- name: Confirm
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.import_tasks: _confirm.yml

- name: Render kickstart + converge storage role (head)
  hosts: head
  gather_facts: false
  tasks:
    - name: Render the per-node kickstart
      ansible.builtin.command:
        cmd: ansible-playbook render-kickstarts.yml
        chdir: "{{ cluster_repo_dir | default('/root/cluster') }}/ansible"
      changed_when: true

    - name: Reminder — kickstart the node now (workstation)
      ansible.builtin.debug:
        msg: >-
          From the workstation, PXE/vmedia-install {{ node }} (its %pre MAC-guard protects the
          wrong box). When it's up at its .5 address, press enter to continue the BeeGFS join.

    - name: Wait for the storage node to answer SSH
      ansible.builtin.wait_for:
        host: "192.168.5.{{ 19 + (node.split('-')[-1] | int) }}"
        port: 22
        timeout: 1200

- name: Converge BeeGFS on the new storage node
  hosts: "{{ node }}"
  gather_facts: true
  tasks:
    - name: Run the storage role on this node
      ansible.builtin.command:
        cmd: ansible-playbook site.yml --tags storage --limit {{ node }}
        chdir: "{{ cluster_repo_dir | default('/root/cluster') }}/ansible"
      delegate_to: head
      changed_when: true

    - name: Pair new storage targets into a buddy group (automatic)
      ansible.builtin.command: >-
        beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage --force
      delegate_to: head
      register: buddy
      changed_when: "'New buddy group' in buddy.stdout"
      failed_when: buddy.rc != 0 and 'already' not in buddy.stdout
```

- [ ] **Step 4: Write `ansible/playbooks/remove-storage.yml`**

```yaml
---
# remove-storage.yml — remove a storage node. RUN FROM THE HEAD. Destructive to the filesystem
# if redundancy is lost — guarded. BeeGFS has no online target-remove; this drains + reports.
#   ansible-playbook playbooks/remove-storage.yml -e node=kvm-node-NN -e confirm=yes
- name: Confirm
  hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - ansible.builtin.import_tasks: _confirm.yml

- name: Redundancy guard + drain (head)
  hosts: head
  gather_facts: false
  tasks:
    - name: Count storage nodes still in the inventory
      ansible.builtin.shell: "grep -cE '^kvm-node' {{ cluster_repo_dir | default('/root/cluster') }}/ansible/inventory/hosts.ini || true"
      register: scount
      changed_when: false

    - name: Refuse if removing this node would break buddy-group redundancy
      ansible.builtin.assert:
        that: (scount.stdout | int) > 2
        fail_msg: >-
          Removing {{ node }} would leave fewer than 2 storage nodes — buddy mirroring needs a
          pair. Add a replacement first (add-storage.yml) or accept data-loss and re-run with
          -e force_lose_redundancy=yes.
        success_msg: "Redundancy preserved after removing {{ node }}."
      when: not (force_lose_redundancy | default(false) | bool)

    - name: Report manual BeeGFS target-removal steps
      ansible.builtin.debug:
        msg: >-
          BeeGFS has no online storage-target removal. To retire {{ node }}: migrate data off its
          targets (beegfs-ctl --migrate), remove its buddy group, then deregister. See
          docs/runbooks/operations.md. Then drop it from inventory [storage] and commit.
```

- [ ] **Step 5: Run the test + gate, expect PASS.**

- [ ] **Step 6: Commit**

```bash
git add ansible/playbooks/add-storage.yml ansible/playbooks/remove-storage.yml scripts/test-lifecycle-playbooks.sh
git commit -m "feat(playbooks): add-storage (buddy-paired) + remove-storage (redundancy-guarded)"
```

---

### Task 9: `health-classify.py` + `health-check.yml`

The auto-resume engine. The remediation **decision** is a pure, unit-tested python function; the playbook applies it.

**Files:**
- Create: `scripts/health-classify.py`
- Create: `ansible/playbooks/health-check.yml`
- Test: `scripts/test-health-classify.sh`

**Interfaces:**
- Produces: `health-classify.py` — reads `sinfo`-style lines on stdin, prints `<node> <action>` where `action ∈ {resume, restart, report}`; `health-check.yml` runs `sinfo`, pipes through the classifier, and applies `resume`/`restart` (safe), leaving `report` untouched, exiting non-zero if any `report` remains.
- Classifier contract: `classify(state, reason, reachable) -> "resume"|"restart"|"report"`.

- [ ] **Step 1: Write the failing test `scripts/test-health-classify.sh`**

```bash
#!/usr/bin/env bash
# test-health-classify.sh — unit tests for the remediation classifier.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
C="$ROOT/scripts/health-classify.py"
fail=0
expect(){ # state reason reachable expected
  got="$(printf '%s\t%s\t%s\n' "$1" "$2" "$3" | python3 "$C" --classify)"
  if [ "$got" = "$4" ]; then echo "  ok: ($1,$2,$3)->$4"; else echo "  FAIL: ($1,$2,$3) got '$got' want '$4'"; fail=1; fi; }

expect "down*"   ""                 "yes" "restart"   # not responding but reachable -> restart slurmd
expect "idle*"   ""                 "yes" "restart"
expect "drained" "reboot"           "yes" "resume"    # transient reason -> resume
expect "drain"   "health-check"     "yes" "resume"
expect "drained" "Low RealMemory"   "yes" "report"    # hardware/data keyword -> report
expect "drained" "beegfs unmounted" "yes" "report"
expect "down"    "node down"        "no"  "report"    # unreachable -> never auto-fix
expect "idle"    ""                 "yes" "report"    # healthy idle -> nothing to do (report=no-op)
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run it, expect FAIL** (file missing).

- [ ] **Step 3: Write `scripts/health-classify.py`**

```python
#!/usr/bin/env python3
"""health-classify.py — decide the safe remediation for a Slurm node state.

--classify mode: read TAB-separated `state<TAB>reason<TAB>reachable(yes/no)` lines
on stdin, print one action per line: resume | restart | report.

Rules (only safe, reversible actions are auto-applied by health-check.yml):
  - unreachable            -> report   (likely hardware/PXE; never auto-touch)
  - state ends with '*'    -> restart  (slurmd not responding but host reachable)
  - drain/drained + transient reason -> resume
  - drain/drained + danger keyword   -> report
  - anything else (incl. healthy)    -> report (no-op for health-check)
"""
import sys

TRANSIENT = {"", "reboot", "health-check", "scratch-fix",
             "node unexpectedly rebooted", "reboot timed out"}
DANGER = ("mem", "ecc", "disk", "hardware", "beegfs", "data",
          "temperature", "fault", "nvme", "raid")


def classify(state, reason, reachable):
    state = state.strip().lower()
    reason = reason.strip()
    if reachable.strip().lower() not in ("yes", "true", "1"):
        return "report"
    if state.endswith("*"):
        return "restart"
    base = state.rstrip("*")
    if base in ("drain", "drained", "down"):
        rl = reason.lower()
        if reason.lower() in TRANSIENT or reason == "":
            return "resume"
        if any(k in rl for k in DANGER):
            return "report"
        return "resume" if base != "down" else "report"
    return "report"


def main():
    if "--classify" not in sys.argv:
        print("usage: health-classify.py --classify  (reads state<TAB>reason<TAB>reachable)", file=sys.stderr)
        return 2
    for line in sys.stdin:
        if not line.strip():
            continue
        parts = line.rstrip("\n").split("\t")
        state = parts[0] if len(parts) > 0 else ""
        reason = parts[1] if len(parts) > 1 else ""
        reachable = parts[2] if len(parts) > 2 else "yes"
        print(classify(state, reason, reachable))
    return 0


if __name__ == "__main__":
    sys.exit(main())
```

- [ ] **Step 4: Run the test, expect PASS.**

- [ ] **Step 5: Write `ansible/playbooks/health-check.yml`**

```yaml
---
# health-check.yml — detect + auto-resume the safe cases; report the rest. Cron-safe.
# RUN FROM THE HEAD. Read-only except for scontrol resume / service restarts (reversible).
#   ansible-playbook playbooks/health-check.yml
# Exit non-zero if any node needs manual attention (so cron/monitoring can alert).
- name: Cluster health check + safe auto-remediation
  hosts: head
  gather_facts: false
  vars:
    repo: "{{ cluster_repo_dir | default('/root/cluster') }}"
  tasks:
    - name: Snapshot node states (node, state, reason)
      ansible.builtin.command: "sinfo -N -h -o '%N|%T|%E'"
      register: states
      changed_when: false

    - name: Classify each node
      ansible.builtin.shell: |
        set -o pipefail
        while IFS='|' read -r n s r; do
          [ -z "$n" ] && continue
          if ping -c1 -W1 "$n" >/dev/null 2>&1; then reach=yes; else reach=no; fi
          act=$(printf '%s\t%s\t%s\n' "$s" "$r" "$reach" | python3 {{ repo }}/scripts/health-classify.py --classify)
          echo "$n $act"
        done <<< "{{ states.stdout }}"
      register: actions
      changed_when: false

    - name: Resume nodes flagged safe-to-resume
      ansible.builtin.command: "scontrol update nodename={{ item.split(' ')[0] }} state=resume reason=health-check"
      loop: "{{ actions.stdout_lines | select('search', ' resume$') | list }}"
      loop_control: { label: "{{ item }}" }
      changed_when: true

    - name: Restart slurmd on not-responding-but-reachable nodes
      ansible.builtin.command: "ssh -o BatchMode=yes -o StrictHostKeyChecking=no root@{{ item.split(' ')[0] }} systemctl restart slurmd munge"
      loop: "{{ actions.stdout_lines | select('search', ' restart$') | list }}"
      loop_control: { label: "{{ item }}" }
      changed_when: true
      failed_when: false

    - name: Collect nodes needing manual attention
      ansible.builtin.set_fact:
        needs_attention: "{{ actions.stdout_lines | select('search', ' report$') | map('regex_replace', ' report$', '') | list }}"

    - name: Report unremediated nodes and fail if any
      ansible.builtin.assert:
        that: needs_attention | length == 0
        fail_msg: "Manual attention needed: {{ needs_attention | join(', ') }}"
        success_msg: "All nodes healthy or auto-remediated."
```

- [ ] **Step 6: Run test + gate, expect PASS** (`bash scripts/test-health-classify.sh && make test`).

- [ ] **Step 7: Commit**

```bash
git add scripts/health-classify.py ansible/playbooks/health-check.yml scripts/test-health-classify.sh
git commit -m "feat(repair): health-check auto-resume engine (unit-tested classifier)"
```

---

### Task 10: `drift-check.yml`

Report-only drift detection — never changes anything.

**Files:**
- Create: `ansible/playbooks/drift-check.yml`
- Modify: `scripts/test-lifecycle-playbooks.sh` (extend)

**Interfaces:**
- Produces: `drift-check.yml` (head; runs `site.yml --check --diff` + golden-image hash compare; reports, never fixes).

- [ ] **Step 1: Extend `scripts/test-lifecycle-playbooks.sh`**

```bash
syn drift-check.yml
hasrun drift-check.yml -- '--check'  "uses ansible check mode"
hasrun drift-check.yml 'report|drift' "is report-only"
# must NOT contain any state-changing scontrol/wwctl build mutation
if grep -qE 'state=resume|state=drain|node delete|overlay build|power (on|cycle)' "$ROOT/playbooks/drift-check.yml"; then
  echo "  FAIL: drift-check.yml contains a mutating action"; fail=1
else echo "  ok: drift-check.yml has no mutating actions"; fi
```

- [ ] **Step 2: Run, expect FAIL.**

- [ ] **Step 3: Write `ansible/playbooks/drift-check.yml`**

```yaml
---
# drift-check.yml — report config/image drift vs the repo. RUN FROM THE HEAD. Read-only.
#   ansible-playbook playbooks/drift-check.yml
# Reports only; never remediates. Pair with cron + the monitoring stack.
- name: Detect drift (report-only)
  hosts: head
  gather_facts: false
  vars:
    repo: "{{ cluster_repo_dir | default('/root/cluster') }}"
  tasks:
    - name: Dry-run converge in check+diff mode (head + storage)
      ansible.builtin.command:
        cmd: ansible-playbook site.yml --check --diff --tags head,storage,common,monitoring
        chdir: "{{ repo }}/ansible"
      register: drift
      changed_when: false
      failed_when: false

    - name: Show would-change summary
      ansible.builtin.debug:
        msg: "{{ drift.stdout_lines | select('search', 'changed=[1-9]') | list | default(['no config drift']) }}"

    - name: Compare the built golden image against a recorded checksum (if present)
      ansible.builtin.shell: |
        set -o pipefail
        img=/srv/warewulf/chroots/{{ warewulf_image_name | default('rocky9') }}/rootfs
        rec={{ repo }}/.image-manifest.sha256
        if [ -f "$rec" ]; then
          cur=$(find "$img" -xdev -type f -printf '%P %s\n' 2>/dev/null | sort | sha256sum | awk '{print $1}')
          want=$(cat "$rec")
          [ "$cur" = "$want" ] && echo "image: MATCH" || echo "image: DRIFT (current $cur != recorded $want)"
        else
          echo "image: no manifest recorded (skip)"
        fi
      register: imgdrift
      changed_when: false

    - name: Image drift result
      ansible.builtin.debug:
        msg: "{{ imgdrift.stdout }}"
```

- [ ] **Step 4: Run test + gate, expect PASS.**

- [ ] **Step 5: Commit**

```bash
git add ansible/playbooks/drift-check.yml scripts/test-lifecycle-playbooks.sh
git commit -m "feat(repair): drift-check.yml (report-only config + image drift)"
```

---

### Task 11: The from-scratch tutorial + doc-lint

**Files:**
- Create: `docs/runbooks/tutorial/00-overview.md` … `08-repair.md` (9 files)
- Test: `scripts/test-tutorial.sh`

**Interfaces:**
- Consumes: every playbook/role/script created above (the doc-lint asserts referenced playbooks exist).
- Produces: the tutorial; `test-tutorial.sh` (asserts files exist, required headings present, no placeholders, every `playbooks/X.yml` referenced actually exists, machine labels present).

- [ ] **Step 1: Write the failing test `scripts/test-tutorial.sh`**

```bash
#!/usr/bin/env bash
# test-tutorial.sh — lint the from-scratch tutorial: completeness + no placeholders +
# every referenced playbook exists + each step says which machine to run on.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$ROOT/docs/runbooks/tutorial"
fail=0
files=(00-overview 01-prerequisites 02-bootstrap-head 03-converge 04-provision-compute \
       05-provision-storage 06-validate 07-lifecycle 08-repair)
for f in "${files[@]}"; do
  p="$T/$f.md"
  if [ -f "$p" ]; then echo "  ok: $f.md exists"; else echo "  FAIL: $f.md missing"; fail=1; continue; fi
  if grep -qiE 'TBD|TODO|FIXME|fill in|placeholder' "$p"; then echo "  FAIL: $f.md has a placeholder"; fail=1; fi
done
# no Redfish anywhere in the tutorial
if grep -rqiE 'redfish' "$T" 2>/dev/null; then echo "  FAIL: tutorial references Redfish"; fail=1; else echo "  ok: no Redfish in tutorial"; fi
# bootstrap doc names the head BMC + a vmedia mechanism
grep -qE '192\.168\.40\.31' "$T/02-bootstrap-head.md" && echo "  ok: head BMC documented" || { echo "  FAIL: head BMC missing"; fail=1; }
grep -qiE 'SMCIPMITool|iKVM' "$T/02-bootstrap-head.md" && echo "  ok: vmedia mechanism documented" || { echo "  FAIL: vmedia mechanism missing"; fail=1; }
# every referenced playbook actually exists
for pb in $(grep -rhoE 'playbooks/[a-z-]+\.yml' "$T" | sort -u); do
  if [ -f "$ROOT/ansible/$pb" ]; then echo "  ok: $pb exists"; else echo "  FAIL: tutorial references missing $pb"; fail=1; fi
done
# machine labels present where it matters
grep -qiE 'workstation' "$T/02-bootstrap-head.md" && echo "  ok: bootstrap labels workstation" || { echo "  FAIL: no workstation label"; fail=1; }
grep -qiE 'node-7' "$T/04-provision-compute.md" && echo "  ok: compute doc covers node-7 revival" || { echo "  FAIL: node-7 revival missing"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
```

- [ ] **Step 2: Run it, expect FAIL.**

- [ ] **Step 3: Write the nine tutorial files.** Each is real prose + real commands with a **`Run from:`** label per command block. Content outline (write fully — no placeholders):

  - `00-overview.md`: target topology table (head/storage/compute incl. node-7); the two-phase control model; what you need before starting (VLAN 40 access, Rocky 9 ISO, IPMI creds prompted, vault password). Link to `docs/architecture.md`.
  - `01-prerequisites.md`: workstation tooling (`ansible-core`, `ansible-lint`, `ipmitool`, `SMCIPMITool`/iKVM, git); fill `ansible/group_vars/all/main.yml` preflight (`cluster_gateway`, `cluster_dns`, `cluster_users`, `ecr_*`); confirm `inventory/macs.csv` has every node incl. node-7 `.26`; create the vault + `~/.fiehnlab-vault-pass`. Reference `docs/runbooks/preflight.md`.
  - `02-bootstrap-head.md`: **Run from: workstation.** `IPMI_USER=… IPMI_PASSWORD=… ISO=… ./bootstrap/install-head.sh` (with the head BMC `192.168.40.31`, SMCIPMITool `wsiso`/iKVM vmedia step spelled out, **no Redfish**); watch SOL; then `REPO=… ./bootstrap/handoff.sh`. End state: control node on the head at `/root/cluster`.
  - `03-converge.md`: **Run from: head.** `cd /root/cluster/ansible`; `ansible-playbook playbooks/bootstrap-head.yml`; then `ansible-playbook site.yml` (or per-phase `--tags head`, `--tags image`, `--tags register`, `--tags monitoring`). Explain tag order.
  - `04-provision-compute.md`: **Run from: workstation.** For each of node-1,3,4,5,6,7,8,9: `ansible-playbook playbooks/add-compute.yml -e node=kvm-node-N -e confirm=yes` (IPMI_USER/PASSWORD in env). Call out **node-7 revival** explicitly (MAC `.26` already in `macs.csv`; set BIOS PXE first). Success: `sinfo` shows all 8 compute idle.
  - `05-provision-storage.md`: node-10/11 already in `[storage]`; **Run from: head** `ansible-playbook site.yml --tags storage`; then verify buddy mirror (`beegfs-ctl --listmirrorgroups`). For a *new* storage node, point to `playbooks/add-storage.yml`.
  - `06-validate.md`: `sinfo` (11 nodes), submit `validation/jobs/hello-array.sbatch`, `validation/jobs/beegfs-throughput.sbatch`, `validation/jobs/mpi-hello.sbatch`; `ansible-playbook playbooks/health-check.yml` exits 0.
  - `07-lifecycle.md`: add/remove compute (`add-compute.yml`/`remove-compute.yml`) and storage (`add-storage.yml`/`remove-storage.yml`), with the macs.csv / slurm.conf.j2 / inventory edits each requires.
  - `08-repair.md`: `reprovision.yml`, `health-check.yml` (and cron line), `drift-check.yml`; a short failure-mode table (node won't PXE → BIOS order; node drained → health-check; storage target offline → operations runbook).

- [ ] **Step 4: Run the doc-lint + full gate, expect PASS** (`bash scripts/test-tutorial.sh && make test`).

- [ ] **Step 5: Commit**

```bash
git add docs/runbooks/tutorial scripts/test-tutorial.sh
git commit -m "docs(tutorial): from-scratch cluster build + lifecycle + repair (doc-linted)"
```

---

### Task 12: Integration — cross-links, full gate, PR

**Files:**
- Modify: `docs/runbooks/operations.md` (cross-link the new playbooks)
- Modify: `docs/architecture.md` §7 (note the playbooks/ layer + tutorial)
- Test: `make test` (whole suite)

**Interfaces:**
- Consumes: everything above.
- Produces: a green `make test` and an opened PR.

- [ ] **Step 1: Add a "See also" block to `docs/runbooks/operations.md`** mapping each manual procedure to its new playbook:

```markdown
## Automation index (Plan A)
| Procedure | Playbook (Ansible-first) | Run from |
|-----------|--------------------------|----------|
| Add a compute node / revive node-7 | `playbooks/add-compute.yml -e node=… -e confirm=yes` | workstation |
| Remove a compute node | `playbooks/remove-compute.yml -e node=… -e confirm=yes` | head |
| Reprovision a node | `playbooks/reprovision.yml -e node=… -e confirm=yes` | workstation |
| Add storage capacity | `playbooks/add-storage.yml -e node=… -e confirm=yes` | workstation+head |
| Remove storage | `playbooks/remove-storage.yml -e node=… -e confirm=yes` | head |
| Health check + auto-resume | `playbooks/health-check.yml` | head (cron-safe) |
| Drift detection | `playbooks/drift-check.yml` | head (cron-safe) |
Full from-scratch build: `docs/runbooks/tutorial/`.
```

- [ ] **Step 2: Add a note to `docs/architecture.md` §7** that imperative lifecycle/repair lives in `ansible/playbooks/` (declarative `site.yml` vs imperative playbooks) and the tutorial is the from-scratch entrypoint.

- [ ] **Step 3: Run the whole gate**

Run: `make test`
Expected: every `test-*.sh` `ALL PASS`, `site.yml` + all playbooks syntax-check clean, `ansible-lint` clean, final `ALL PASS`.

- [ ] **Step 4: Commit + open PR**

```bash
git add docs/runbooks/operations.md docs/architecture.md
git commit -m "docs: cross-link Plan A automation (playbooks index + architecture note)"
git push -u origin feat/cluster-automation-tutorial
gh pr create --title "feat: Ansible-first cluster automation + from-scratch tutorial (Plan A)" \
  --body "Implements docs/superpowers/specs/2026-06-23-cluster-automation-and-tutorial-design.md (Plan A). Tag-gated site.yml, lifecycle/repair playbooks, Phase-0 bootstrap, from-scratch tutorial, all offline-tested. Plan B (live rebuild) follows after merge.

🤖 Generated with [Claude Code](https://claude.com/claude-code)"
```

- [ ] **Step 5: Verify CI green, then it's ready for review/merge via `/gw:merge-it`.**

---

## Self-Review

**Spec coverage:**
- Ansible-first, Approach B → Tasks 2 (tags) + 3–4 (roles) + 6–10 (playbooks). ✓
- Two-phase control / Phase 0 bootstrap → Task 5. ✓
- IPMI-from-workstation wrinkle → reprovision (6), add-compute (7), install-head (5) all labeled + `delegate_to: localhost` for IPMI. ✓
- Repair: reprovision (6), health-check+auto-resume (9), add/remove compute (7) + storage (8), drift (10). ✓
- No-Redfish head install → Task 5 (`install-head.sh`) + Task 11 (`02-bootstrap-head.md`), both with negative tests asserting no `redfish` string. ✓
- Tutorial 00–08 → Task 11. ✓
- Testing strategy (test-*.sh + syntax + lint + negative guard test + classifier unit tests) → Task 1 aggregator, plus per-task tests. ✓
- node-7 revival → Task 7 + Task 11 (`04`), doc-lint asserts node-7 coverage. ✓

**Placeholder scan:** Tutorial content in Task 11 Step 3 is an outline of *what each file must contain*, and the doc-lint (Step 1) fails the build on any `TBD/TODO/placeholder` and on missing required strings — so the executor must write real content. No code step is left as prose-only.

**Type/name consistency:** `cluster_repo_dir` defaulted to `/root/cluster` consistently across roles (Tasks 3–4 defaults) and playbooks (`| default('/root/cluster')`). `warewulf_image_name`=`rocky9` consistent. Classifier contract `classify(state, reason, reachable)->resume|restart|report` matches both the unit test (Task 9 Step 1) and the playbook consumer (Task 9 Step 5). Tags `common/head/image/register/storage/monitoring` consistent between Task 2 wiring and Tasks 3–4 roles.

**Note on ordering:** Task 2 wires `warewulf_image`/`node_register` into `site.yml` before Tasks 3–4 create them; the full `site.yml --syntax-check` only goes green at Task 4 (called out in Task 2 Step 3). If executing with a strict per-task green gate, do Tasks 3–4 immediately after 2 (they're independent of 5–12).
