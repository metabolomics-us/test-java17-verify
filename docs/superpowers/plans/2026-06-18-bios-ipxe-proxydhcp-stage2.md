# BIOS-iPXE proxyDHCP stage-2 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make legacy **BIOS** G7 nodes complete provisioning after the gPXE→iPXE chainload — i.e. get real iPXE (`undionly.kpxe`) to actually fetch the Warewulf HTTP stage-2 under proxyDHCP — and prove it by bringing node-8 up on the Warewulf image (`IDLE`).

**Architecture:** Staged A→B. **Stage A** (cheap, reversible, also diagnostic): hand *BIOS* real-iPXE a tiny iPXE script over **TFTP** (`warewulf-stage2.ipxe`) that re-runs `dhcp` then `chain`s the Warewulf HTTP endpoint, scoping it by DHCP client-arch 0 so node-9/UEFI keeps its proven direct-HTTP path. **Stage B** (only if A fails): replace the stock 2020 `undionly.kpxe` with a custom iPXE built from current source with HTTP + a serial console (so SOL becomes a real diagnostic), persisted via the head role.

**Tech Stack:** Ansible (head role), dnsmasq proxyDHCP, iPXE/gPXE, Warewulf 4.7, the cluster SSH key (head), workstation `ipmitool` (node-8 BMC `192.168.40.27`, user `diego`) + SOL, iPXE build toolchain (Stage B, on the workstation).

**Spec:** `docs/superpowers/specs/2026-06-18-bios-ipxe-proxydhcp-stage2-design.md`

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `ansible/roles/head/templates/warewulf-stage2.ipxe.j2` | iPXE chain script served to BIOS real-iPXE over TFTP | **create** |
| `ansible/roles/head/templates/dnsmasq-proxy.conf.j2` | proxyDHCP config | add `bios` arch match; split stage-2 `dhcp-boot` BIOS(TFTP)/non-BIOS(HTTP) |
| `ansible/roles/head/tasks/warewulf.yml` | head PXE/Warewulf setup | add task to template the stage-2 script into the tftproot |
| `ansible/roles/head/files/undionly.kpxe` | custom serial+HTTP iPXE binary (Stage B only) | **create** (built artifact) |

Tasks 1 (offline, grep-gated) and 2 (live deploy + node-8 verify) are **Stage A**. Tasks 3–4 are **Stage B** and are executed **only if Task 2 fails** (node-8 still does not reach the Warewulf image).

This repo has **no dnsmasq/iPXE unit-test harness**; offline verification is grep gates + Jinja/`dnsmasq --test`, and the real proof is the live node-8 boot. Do not invent a test framework.

---

## Task 1: Stage-A — TFTP chain-script + arch-split stage-2 (offline, grep-gated)

**Files:**
- Create: `ansible/roles/head/templates/warewulf-stage2.ipxe.j2`
- Modify: `ansible/roles/head/templates/dnsmasq-proxy.conf.j2`
- Modify: `ansible/roles/head/tasks/warewulf.yml`

- [ ] **Step 1: Confirm the new directives are absent (gate "fails")**

Run:
```bash
grep -nE 'set:bios,option:client-arch|warewulf-stage2\.ipxe|tag:bios' \
  ansible/roles/head/templates/dnsmasq-proxy.conf.j2 ansible/roles/head/tasks/warewulf.yml
```
Expected: no output.

- [ ] **Step 2: Create the BIOS stage-2 iPXE chain script template**

Create `ansible/roles/head/templates/warewulf-stage2.ipxe.j2` with exactly:
```
#!ipxe
# {{ ansible_managed }}
# Stage-2 chain script for BIOS real-iPXE under proxyDHCP. Delivered over TFTP
# (which undionly.kpxe reliably supports — it just loaded that way), it re-runs
# DHCP to obtain an IP, then chains the Warewulf iPXE HTTP endpoint. UEFI iPXE
# (node-9) does NOT use this path — it still gets the HTTP URL directly.
# NOTE: ${mac:hexhyp} is iPXE runtime syntax. Jinja does not touch ${...}, so it
# reaches iPXE verbatim and is expanded on the node at boot.
dhcp
chain http://{{ head_ip }}:9873/ipxe/${mac:hexhyp}
```

- [ ] **Step 3: Add the BIOS client-arch match in the dnsmasq template**

In `ansible/roles/head/templates/dnsmasq-proxy.conf.j2`, find:
```
dhcp-userclass=set:gpxe,gPXE
```
and add immediately after it:
```
dhcp-userclass=set:gpxe,gPXE
# Tag legacy BIOS clients by DHCP client-arch 0 (UEFI x64 is 7/9). Used to give BIOS
# real-iPXE its stage-2 over TFTP (see dhcp-boot below) while leaving the proven
# UEFI/node-9 direct-HTTP path untouched. The logs show node-8 as PXEClient:Arch:00000.
dhcp-match=set:bios,option:client-arch,0
```

- [ ] **Step 4: Split the stage-2 dhcp-boot by architecture**

In the same file, find:
```
dhcp-boot=tag:ipxe,tag:!gpxe,http://{{ head_ip }}:9873/ipxe/${mac:hexhyp}
```
and replace that single line with:
```
# Stage 2, BIOS real-iPXE: deliver a TFTP chain script (option-67 HTTP URLs are not
# consumed by BIOS iPXE under proxyDHCP — it loops and falls back to disk). dnsmasq
# uses the FIRST matching dhcp-boot, so this BIOS line must precede the UEFI line.
dhcp-boot=tag:ipxe,tag:!gpxe,tag:bios,warewulf-stage2.ipxe
# Stage 2, UEFI real-iPXE (node-9): unchanged, proven direct-HTTP path.
dhcp-boot=tag:ipxe,tag:!gpxe,tag:!bios,http://{{ head_ip }}:9873/ipxe/${mac:hexhyp}
```

- [ ] **Step 5: Add the head-role task to stage the script into the tftproot**

In `ansible/roles/head/tasks/warewulf.yml`, find:
```yaml
- name: dnsmasq proxyDHCP config (coexists with the {{ cluster_gateway }} DHCP server)
  ansible.builtin.template:
    src: dnsmasq-proxy.conf.j2
    dest: /etc/dnsmasq.d/warewulf-proxy.conf
    mode: "0644"
  notify: restart dnsmasq
```
and add immediately after that task:
```yaml
- name: Stage-2 iPXE chain script for BIOS nodes under proxyDHCP
  ansible.builtin.template:
    src: warewulf-stage2.ipxe.j2
    dest: /var/lib/tftpboot/warewulf-stage2.ipxe
    mode: "0644"
```

- [ ] **Step 6: Confirm directives present + YAML parses (gate "passes")**

Run:
```bash
grep -cE 'set:bios,option:client-arch|tag:bios,warewulf-stage2\.ipxe|tag:!bios,http' \
  ansible/roles/head/templates/dnsmasq-proxy.conf.j2
test -f ansible/roles/head/templates/warewulf-stage2.ipxe.j2 && echo "script template present"
grep -n 'warewulf-stage2.ipxe' ansible/roles/head/tasks/warewulf.yml
python3 -c "import yaml; yaml.safe_load(open('ansible/roles/head/tasks/warewulf.yml')); print('YAML OK')"
```
Expected: `3` (arch match + two split dhcp-boot lines), then `script template present`, the grep line(s) for the new task, then `YAML OK`.

- [ ] **Step 7: Commit**

```bash
git add ansible/roles/head/templates/warewulf-stage2.ipxe.j2 \
        ansible/roles/head/templates/dnsmasq-proxy.conf.j2 \
        ansible/roles/head/tasks/warewulf.yml
git commit -m "fix(ansible): deliver BIOS iPXE stage-2 via TFTP chain script under proxyDHCP"
```

---

## Task 2: Stage-A — deploy + live verify on node-8 (decision gate)

**Live hardware.** Head via the cluster key `/home/diego/.ssh/fiehnlab_cluster_ed25519` (root@`128.120.143.172`). node-8 BMC `192.168.40.27` (user `diego`) is reachable only from the workstation; ask the operator for the iLO password and pass it as `IPMI_PASSWORD` (never store it). node-8 is currently on its old OS; provisioning it wipes that OS — **already approved**.

- [ ] **Step 1: Get the branch onto the head**

From the workstation:
```bash
git bundle create /tmp/stage2.bundle fix/bios-ipxe-proxydhcp-stage2
scp -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no /tmp/stage2.bundle root@128.120.143.172:/root/cluster/
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 \
  'cd /root/cluster && git fetch /root/cluster/stage2.bundle fix/bios-ipxe-proxydhcp-stage2 && git checkout -B fix/bios-ipxe-proxydhcp-stage2 FETCH_HEAD && git log --oneline -1'
```
Expected: branch tip is the Task 1 commit.

- [ ] **Step 2: Deploy the dnsmasq config + stage-2 script (targeted play)**

`site.yml --limit head` aborts at the pre-existing BeeGFS-repo egress failure in the `common` play before the head play runs, so deploy only the two needed tasks with a focused play. On the head, create `/root/cluster/ansible/deploy-stage2.yml`:
```yaml
---
- name: Deploy BIOS stage-2 proxyDHCP fix
  hosts: head
  tasks:
    - name: dnsmasq proxyDHCP config
      ansible.builtin.template:
        src: roles/head/templates/dnsmasq-proxy.conf.j2
        dest: /etc/dnsmasq.d/warewulf-proxy.conf
        mode: "0644"
    - name: Stage-2 iPXE chain script for BIOS nodes
      ansible.builtin.template:
        src: roles/head/templates/warewulf-stage2.ipxe.j2
        dest: /var/lib/tftpboot/warewulf-stage2.ipxe
        mode: "0644"
```
Then run, verify, and restart dnsmasq:
```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  cd /root/cluster/ansible && ansible-playbook deploy-stage2.yml --limit head &&
  echo "--- live config ---" &&
  grep -nE "set:bios,option:client-arch|tag:bios,warewulf-stage2|tag:!bios,http" /etc/dnsmasq.d/warewulf-proxy.conf &&
  echo "--- staged script ---" && cat /var/lib/tftpboot/warewulf-stage2.ipxe &&
  dnsmasq --test && systemctl restart dnsmasq && systemctl is-active dnsmasq'
```
Expected: the three new directives in the live config; the rendered `warewulf-stage2.ipxe` (with the real head IP and a literal `${mac:hexhyp}`); `dnsmasq: syntax check OK.`; `active`.

- [ ] **Step 3: Start SOL capture on the workstation, then power-cycle node-8**

Operator supplies the iLO password. On the workstation:
```bash
export IPMI_PASSWORD='<node-8 iLO password>'
ipmitool -I lanplus -H 192.168.40.27 -U diego -E sol deactivate 2>/dev/null
rm -f /tmp/node8-sol.log
timeout 300 bash -c "tail -f /dev/null | ipmitool -I lanplus -H 192.168.40.27 -U diego -E sol activate" > /tmp/node8-sol.log 2>&1 &
sleep 2
ipmitool -I lanplus -H 192.168.40.27 -U diego -E chassis power reset
unset IPMI_PASSWORD
```
(SOL likely shows only ANSI noise unless serial redirection is set — that's expected in Stage A; the dnsmasq/warewulfd logs are the authoritative signal here.)

- [ ] **Step 4: Read the head logs for the decisive signals**

On the head, wait for and capture node-8's boot (MAC `28:92:4a:d1:e2:c0`):
```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  for _ in $(seq 1 40); do journalctl -u dnsmasq -u warewulfd --since "5 min ago" --no-pager \
    | grep -qiE "warewulf-stage2|28-92-4a" && break; sleep 6; done
  echo "=== dnsmasq/tftp/warewulfd for node-8 ===";
  journalctl -u dnsmasq -u warewulfd --since "6 min ago" --no-pager \
    | grep -iE "28:92:4a:d1:e2:c0|28-92-4a|warewulf-stage2|kvm-node-8" | grep -v kvm-node-9 | tail -40'
```
Decisive signals, in order:
1. `bootfile name: warewulf-stage2.ipxe` for the BIOS iPXE request (arch split worked).
2. `dnsmasq-tftp[...]: sent /var/lib/tftpboot/warewulf-stage2.ipxe ...` — **iPXE fetched the script** (delivery works).
3. `warewulfd` requests from `28-92-4a...` for `ipxe`/`kernel`/`image` — **the HTTP chain succeeded**.

- [ ] **Step 5: Confirm node-8 reaches the Warewulf image (PASS) or record the failure mode (→ Stage B)**

On the head:
```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  scontrol show node kvm-node-8 | tr " " "\n" | grep -E "^State=";
  ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
    root@192.168.5.27 "systemctl is-active slurmd; findmnt -no SOURCE,FSTYPE /localscratch" 2>&1 | head'
```
**PASS** (Stage A fixed it): cluster-key SSH works, `slurmd active`, `/localscratch` ext4, node trends to `State=IDLE`. **Stop here — skip Tasks 3–4.** Proceed to Step 6.

**FAIL** (→ Stage B): record which signal from Step 4 was the last to appear:
- If signal 2 appeared but not 3 → iPXE fetched the script but the HTTP `chain` failed → `undionly.kpxe` HTTP/driver problem → Stage B.
- If signal 1 appeared but not 2 → BIOS iPXE still won't consume the TFTP `dhcp-boot` → proxyDHCP/driver problem → Stage B (serial console needed to see why).
Note the finding in the commit/PR and proceed to Task 3.

- [ ] **Step 6 (PASS path only): record outcome + clean up**

On the head: `rm -f /root/cluster/stage2.bundle /root/cluster/ansible/deploy-stage2.yml`.
Update memory `g7-nodes-run-old-os-do-not-reprovision.md`: Stage A fixed BIOS stage-2; node-8 provisioned to `IDLE` over gPXE→iPXE→TFTP-chain→HTTP. Then go to the "Ship" section.

---

## Task 3 (Stage B, only if Task 2 failed): build custom serial+HTTP iPXE

**Files:**
- Create: `ansible/roles/head/files/undionly.kpxe` (built artifact)
- Modify: `ansible/roles/head/tasks/warewulf.yml`

- [ ] **Step 1: Install build deps + clone iPXE on the workstation**

The workstation has internet egress (the head does not). Install toolchain (Debian/Ubuntu shown; adjust for the workstation's distro):
```bash
sudo apt-get update && sudo apt-get install -y git gcc binutils make perl liblzma-dev mtools
rm -rf /tmp/ipxe && git clone https://github.com/ipxe/ipxe.git /tmp/ipxe
```
Expected: clone succeeds; `ls /tmp/ipxe/src/Makefile` exists.

- [ ] **Step 2: Enable serial console (HTTP is on by default)**

Enable the serial console so SOL shows iPXE output:
```bash
sed -i 's@^//#define\s*CONSOLE_SERIAL@#define CONSOLE_SERIAL@; s@^#undef\s*CONSOLE_SERIAL@#define CONSOLE_SERIAL@' /tmp/ipxe/src/config/console.h
grep -nE 'CONSOLE_SERIAL|CONSOLE_PCBIOS' /tmp/ipxe/src/config/console.h
grep -nE 'DOWNLOAD_PROTO_HTTP' /tmp/ipxe/src/config/general.h
```
Expected: `CONSOLE_SERIAL` is now an active `#define`; `CONSOLE_PCBIOS` remains defined; `DOWNLOAD_PROTO_HTTP` is present (iPXE enables HTTP by default — leave it). iPXE's default serial is 115200 8N1 on COM1, which matches the iLO virtual serial port.

- [ ] **Step 3: Build `undionly.kpxe`**

```bash
make -C /tmp/ipxe/src -j"$(nproc)" bin/undionly.kpxe
ls -l /tmp/ipxe/src/bin/undionly.kpxe
```
Expected: build completes; `bin/undionly.kpxe` exists (typically larger than the 88 KB stock binary). If the build errors on a missing header, install the named `-dev` package and re-run.

- [ ] **Step 4: Vendor the binary into the repo + add the install task**

```bash
mkdir -p ansible/roles/head/files
cp /tmp/ipxe/src/bin/undionly.kpxe ansible/roles/head/files/undionly.kpxe
```
In `ansible/roles/head/tasks/warewulf.yml`, find:
```yaml
- name: Stage iPXE bootloader (undionly.kpxe) into the TFTP root
  ansible.builtin.shell: |
    set -e
    src=$(ls /usr/share/ipxe/undionly.kpxe /usr/share/ipxe/undionly.kpxe.0 \
             /usr/share/ipxe/ipxe-undionly.kpxe 2>/dev/null | head -1)
    [ -n "$src" ] || { echo "undionly.kpxe not found under /usr/share/ipxe (ipxe-bootimgs)"; exit 1; }
    install -m 0644 "$src" /var/lib/tftpboot/undionly.kpxe
  args:
    creates: /var/lib/tftpboot/undionly.kpxe
```
and add immediately after it:
```yaml
- name: Override undionly.kpxe with custom serial+HTTP iPXE build (BIOS stage-2 fix)
  # Stock ipxe-bootimgs (EL9, 2020) loops on the proxyDHCP stage-2; this build
  # (current iPXE, serial console for SOL visibility) replaces it. See
  # docs/superpowers/specs/2026-06-18-bios-ipxe-proxydhcp-stage2-design.md.
  ansible.builtin.copy:
    src: undionly.kpxe
    dest: /var/lib/tftpboot/undionly.kpxe
    mode: "0644"
  notify: restart dnsmasq
```

- [ ] **Step 5: Verify task present + YAML parses, then commit**

```bash
grep -n 'Override undionly.kpxe with custom' ansible/roles/head/tasks/warewulf.yml
test -s ansible/roles/head/files/undionly.kpxe && echo "binary vendored"
python3 -c "import yaml; yaml.safe_load(open('ansible/roles/head/tasks/warewulf.yml')); print('YAML OK')"
git add ansible/roles/head/files/undionly.kpxe ansible/roles/head/tasks/warewulf.yml
git commit -m "fix(ansible): custom serial+HTTP iPXE undionly.kpxe for BIOS proxyDHCP stage-2"
```
Expected: grep line, `binary vendored`, `YAML OK`, commit succeeds.

---

## Task 4 (Stage B, only if Task 2 failed): deploy custom iPXE + live verify on node-8

- [ ] **Step 1: Re-bundle and update the head's checkout**

```bash
git bundle create /tmp/stage2.bundle fix/bios-ipxe-proxydhcp-stage2
scp -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no /tmp/stage2.bundle root@128.120.143.172:/root/cluster/
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 \
  'cd /root/cluster && git fetch /root/cluster/stage2.bundle fix/bios-ipxe-proxydhcp-stage2 && git checkout -B fix/bios-ipxe-proxydhcp-stage2 FETCH_HEAD && git log --oneline -1'
```

- [ ] **Step 2: Install the custom binary into the tftproot**

The stock-staging task has `creates:` guard, so overwrite explicitly. On the head:
```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  install -m 0644 /root/cluster/ansible/roles/head/files/undionly.kpxe /var/lib/tftpboot/undionly.kpxe &&
  ls -l /var/lib/tftpboot/undionly.kpxe && systemctl restart dnsmasq && systemctl is-active dnsmasq'
```
Expected: the binary size matches the custom build (not 88519); `active`.

- [ ] **Step 3: Power-cycle node-8 with SOL capturing (serial now works)**

Same as Task 2 Step 3 (operator supplies the iLO password). With the serial-console iPXE, `/tmp/node8-sol.log` should now contain real iPXE output (`iPXE x.y.z ... http://...`, and any error such as `Connection timed out (http://...)` or `Operation not supported`).

- [ ] **Step 4: Read SOL + head logs; confirm PASS**

```bash
echo "=== node-8 serial (iPXE) ==="; grep -aiE 'iPXE|http://|tftp|error|timed out|no such|Operation' /tmp/node8-sol.log | tail -40
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  journalctl -u dnsmasq -u warewulfd --since "6 min ago" --no-pager | grep -iE "28-92-4a|warewulf-stage2|kvm-node-8" | grep -v kvm-node-9 | tail -40;
  scontrol show node kvm-node-8 | tr " " "\n" | grep -E "^State=";
  ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
    root@192.168.5.27 "systemctl is-active slurmd; findmnt -no SOURCE,FSTYPE /localscratch" 2>&1 | head'
```
**PASS:** warewulfd serves node-8; cluster-key SSH works; `slurmd active`; `/localscratch` ext4; node trends to `State=IDLE`.
If still failing, the serial log now shows iPXE's exact error — capture it, stop, and report it (do not loop blindly); the next fix (e.g. a specific NIC driver flag or `dhcp`/`ifconf` tweak in the chain script) will be a new, evidence-driven iteration.

- [ ] **Step 5: Clean up + record outcome**

On the head: `rm -f /root/cluster/stage2.bundle /root/cluster/ansible/deploy-stage2.yml`.
Update memory `g7-nodes-run-old-os-do-not-reprovision.md`: Stage B (custom serial+HTTP iPXE) fixed BIOS stage-2; node-8 provisioned to `IDLE`; serial console now available on SOL for future G7 nodes.

---

## Ship

After node-8 is verified `IDLE` (via Stage A or Stage B), ship via `/gw:merge-it --skip-presentation` (GitGuardian advisory; `main` unprotected — squash-merge).

---

## Notes for the implementer

- Tasks 1–2 are Stage A; run them in order. Tasks 3–4 are Stage B and run **only if Task 2 fails**. If Stage A passes, Tasks 3–4 are dropped entirely (mark them N/A).
- The only destructive effect is provisioning node-8 (wiping its old OS) — explicitly approved. Other G7 nodes are unaffected by config alone (they boot disk-first until their RBSU is set to PXE).
- Credentials: the iLO password is requested per-session and never stored. `ipmitool` runs on the workstation (only it has the `192.168.40.0/24` BMC route); the deploy/log steps run on the head.
- If `dnsmasq --test` fails after Task 1's deploy, the running dnsmasq is NOT restarted (the `&&` chain stops) — fix the template and redeploy before the running config is affected.
- `option:client-arch` is dnsmasq's name for DHCP option 93; if a dnsmasq build rejects the name, use the numeric form `93` (`dhcp-match=set:bios,93,0`) and re-run `dnsmasq --test`.
