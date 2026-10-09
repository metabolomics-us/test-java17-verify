# proxyDHCP gPXE→iPXE Chainload Fix Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the head's proxyDHCP route legacy **gPXE** clients (the G7 nodes' NC522SFP 10G oROM) through a stage-1 `undionly.kpxe` chainload to real iPXE, instead of misclassifying them as iPXE and dead-ending them on the HTTP stage-2.

**Architecture:** gPXE sets DHCP option 175 (so it's tagged `ipxe`) but identifies by **user-class `gPXE`**. Add a `gpxe` tag on that user-class, give `gpxe` clients `undionly.kpxe` over TFTP (→ real iPXE), and exclude `gpxe` from the HTTP stage-2 `dhcp-boot`. Pure dnsmasq-config change in `dnsmasq-proxy.conf.j2`, deployed by the head role.

**Tech Stack:** Ansible (head role), dnsmasq proxyDHCP, iPXE/gPXE, Warewulf 4.7, the cluster SSH key (head) + workstation `ipmitool` (G7 BMCs on `192.168.40.x`).

**Spec:** `docs/superpowers/specs/2026-06-18-proxydhcp-gpxe-chainload-design.md`

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `ansible/roles/head/templates/dnsmasq-proxy.conf.j2` | proxyDHCP config served to PXE clients | add gPXE user-class match + stage-1 service; exclude gPXE from stage-2 |
| `ansible/roles/head/tasks/warewulf.yml` | head PXE/Warewulf setup | add task to remove the orphaned `warewulf-chain.ipxe` |

Task 1 and Task 2 are offline edits (grep-gated; this repo has no dnsmasq unit-test harness). Task 3 is the live deploy + node-8 verification.

---

## Task 1: gPXE detection + chainload in the proxyDHCP template

**Files:**
- Modify: `ansible/roles/head/templates/dnsmasq-proxy.conf.j2` (lines 18-19, ~27, ~33)

- [ ] **Step 1: Confirm the new directives are absent (gate "fails")**

Run:
```bash
grep -nE 'set:gpxe,user-class|tag:gpxe,x86PC|tag:ipxe,tag:!gpxe' ansible/roles/head/templates/dnsmasq-proxy.conf.j2
```
Expected: no output (none present yet).

- [ ] **Step 2: Add the gPXE user-class match**

In `ansible/roles/head/templates/dnsmasq-proxy.conf.j2`, find:
```
# iPXE clients identify themselves with DHCP option 175.
dhcp-match=set:ipxe,175
```
and change it to:
```
# iPXE clients identify themselves with DHCP option 175.
dhcp-match=set:ipxe,175
# gPXE (iPXE's legacy predecessor — e.g. the NC522SFP 10GbE oROM on the G7 nodes) ALSO
# sets option 175, so the line above tags it ipxe. Tag it separately by user-class so we do
# NOT send it to the HTTP stage-2 (which legacy gPXE cannot run). It instead gets
# undionly.kpxe below and chainloads real iPXE, which then takes the normal stage-2 path.
dhcp-match=set:gpxe,user-class,gPXE
```

- [ ] **Step 3: Add a stage-1 service for gPXE**

In the same file, find the BIOS stage-1 line:
```
pxe-service=tag:!ipxe,x86PC,"Warewulf iPXE (BIOS)",undionly.kpxe
```
and add a gPXE-specific line immediately after it (gPXE is tagged `ipxe`, so the `tag:!ipxe` line skips it — it needs its own):
```
pxe-service=tag:!ipxe,x86PC,"Warewulf iPXE (BIOS)",undionly.kpxe
pxe-service=tag:gpxe,x86PC,"Warewulf iPXE (gPXE->iPXE)",undionly.kpxe
```

- [ ] **Step 4: Exclude gPXE from the stage-2 HTTP chain**

In the same file, find:
```
dhcp-boot=tag:ipxe,http://{{ head_ip }}:9873/ipxe/${mac:hexhyp}
```
and change it to:
```
dhcp-boot=tag:ipxe,tag:!gpxe,http://{{ head_ip }}:9873/ipxe/${mac:hexhyp}
```

- [ ] **Step 5: Confirm the directives are present (gate "passes")**

Run:
```bash
grep -cE 'set:gpxe,user-class|tag:gpxe,x86PC|tag:ipxe,tag:!gpxe' ansible/roles/head/templates/dnsmasq-proxy.conf.j2
```
Expected: `3` (all three new directives present).

- [ ] **Step 6: Commit**

```bash
git add ansible/roles/head/templates/dnsmasq-proxy.conf.j2
git commit -m "fix(ansible): proxyDHCP routes gPXE through undionly.kpxe chainload to real iPXE"
```

---

## Task 2: Remove the orphaned warewulf-chain.ipxe via the head role

**Files:**
- Modify: `ansible/roles/head/tasks/warewulf.yml` (near the stale-`ww4-*` cleanup)

- [ ] **Step 1: Confirm the cleanup task is absent (gate "fails")**

Run:
```bash
grep -n 'warewulf-chain.ipxe' ansible/roles/head/tasks/warewulf.yml
```
Expected: no output.

- [ ] **Step 2: Locate the existing stale-config cleanup task**

In `ansible/roles/head/tasks/warewulf.yml`, find the task that removes stale Warewulf dnsmasq configs (around line 59), which looks like:
```yaml
- name: Remove stale warewulf-generated dnsmasq DHCP config (conflicts with proxyDHCP)
  ansible.builtin.file:
    path: "/etc/dnsmasq.d/{{ item }}"
    state: absent
  loop: [ww4-hosts.conf, ww4-listen.conf]
  notify: restart dnsmasq
```

- [ ] **Step 3: Add a cleanup task for the orphaned tftpboot file**

Immediately after that task, add:
```yaml
- name: Remove orphaned warewulf-chain.ipxe (remnant of an unpersisted live PXE fix)
  ansible.builtin.file:
    path: /var/lib/tftpboot/warewulf-chain.ipxe
    state: absent
```

- [ ] **Step 4: Confirm the task is present + the YAML still parses (gate "passes")**

Run:
```bash
grep -n 'warewulf-chain.ipxe' ansible/roles/head/tasks/warewulf.yml && \
python3 -c "import yaml,sys; yaml.safe_load(open('ansible/roles/head/tasks/warewulf.yml')); print('YAML OK')"
```
Expected: the matching grep line, then `YAML OK`.

- [ ] **Step 5: Commit**

```bash
git add ansible/roles/head/tasks/warewulf.yml
git commit -m "chore(ansible): remove orphaned warewulf-chain.ipxe from tftproot"
```

---

## Task 3: Deploy + live verify on node-8 (provisions node-8)

**Live hardware.** Head reached via the cluster key `/home/admin/.ssh/fiehnlab_cluster_ed25519` (root@`128.120.143.172`). G7 BMCs are on `192.168.40.x` and reachable **only from the workstation** (`VLAN 40`) — so `ipmitool` runs on the workstation. node-8's iLO is `192.168.40.27`, user `admin`; ask the operator for the iLO password and pass it as `IPMI_PASSWORD` (never store it). node-8 RBSU is already set to 10G PXE / IPL:1.

- [ ] **Step 1: Get the branch onto the head**

From the workstation:
```bash
git bundle create /tmp/gpxe.bundle fix/proxydhcp-gpxe-chainload
scp -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no /tmp/gpxe.bundle root@128.120.143.172:/root/cluster/
ssh -i /home/admin/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 \
  'cd /root/cluster && git fetch /root/cluster/gpxe.bundle fix/proxydhcp-gpxe-chainload && git checkout -B fix/proxydhcp-gpxe-chainload FETCH_HEAD && git log --oneline -1'
```
Expected: branch tip is the Task 2 commit.

- [ ] **Step 2: Deploy the head config + restart dnsmasq**

On the head. (The head play fails partway at the "BeeGFS repo" task — a known pre-existing DNS-egress issue — but `warewulf.yml` runs *before* `beegfs.yml`, so the proxy config is templated; the play just doesn't reach its handlers, so restart dnsmasq manually.)
```bash
cd /root/cluster
( cd ansible && ansible-playbook site.yml --limit head ) ; echo "playbook rc=$? (BeeGFS-repo failure expected)"
grep -E 'set:gpxe,user-class|tag:gpxe,x86PC|tag:ipxe,tag:!gpxe' /etc/dnsmasq.d/warewulf-proxy.conf
ls -l /var/lib/tftpboot/warewulf-chain.ipxe 2>&1 | grep -q 'No such file' && echo "orphan removed"
dnsmasq --test && systemctl restart dnsmasq && systemctl is-active dnsmasq
```
Expected: the three new directives present in the live config; `orphan removed`; `dnsmasq: syntax check OK`; `active`.

- [ ] **Step 3: Reprovision node-8 (re-register + watch the chain), power-cycle from the workstation**

On the head, start the re-register/verify with no auto-reboot (the head can't reach the BMC):
```bash
cd /root/cluster
GATEWAY=192.168.5.1 REBOOT=none WAIT_UP=90 nohup ./scripts/reprovision-node.sh kvm-node-8 > reprovision-node8-gpxe.log 2>&1 &
# wait for it to reach the "3/6 reboot" stage (re-register + overlay done), then power-cycle:
for _ in $(seq 1 30); do grep -q '3/6 reboot' reprovision-node8-gpxe.log && break; sleep 5; done
```
Then, from the **workstation** (BMC network), power-cycle node-8 (operator supplies the iLO password):
```bash
IPMI_PASSWORD='<node-8 iLO password>' ipmitool -I lanplus -H 192.168.40.27 -U admin -E chassis power cycle
```

- [ ] **Step 4: Confirm the full chain on the head logs**

While node-8 boots, on the head:
```bash
journalctl -u dnsmasq -u warewulfd --since '3 min ago' --no-pager \
  | grep -iE '28:92:4a:d1:e2:c0|kvm-node-8' | grep -v kvm-node-9 | tail -30
```
Expected progression for node-8's MAC: a `gPXE` user-class request → it now gets `undionly.kpxe` (TFTP) → a **second** request as real iPXE (no gPXE user-class) → `http://…:9873/ipxe/28-92-…` with **warewulfd SERV** lines (image/kernel served) — i.e. the chain now completes (unlike before, where warewulfd served node-8 nothing).

- [ ] **Step 5: Confirm node-8 comes up on the Warewulf image**

Wait for `reprovision-node8-gpxe.log` to finish (`PASS` line), then on the head:
```bash
scontrol show node kvm-node-8 | tr ' ' '\n' | grep -E '^State=|^TmpDisk='
ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.5.27 \
  'systemctl is-active slurmd; findmnt -no SOURCE,FSTYPE,SIZE /localscratch'
```
Expected: `reprovision-node.sh` ends `PASS`; node-8 `State=IDLE` (TmpDisk ~900000 for a G7); cluster-key SSH now works (new image), `slurmd active`, `/localscratch` mounted ext4. **node-8's old OS is now wiped — intended.**

- [ ] **Step 6: Record outcome**

Update memory `g7-nodes-run-old-os-do-not-reprovision.md`: the proxyDHCP gPXE fix is in place and node-8 provisioned successfully over 10G PXE (gPXE→iPXE chainload), reaching `IDLE`.

---

## Notes for the implementer

- Tasks 1–2 are offline, grep-gated; run them in order. Task 3 depends on both.
- Task 3's only destructive effect is provisioning node-8 (wiping its old OS) — explicitly intended. Other G7 nodes are unaffected by the config alone (they still boot disk-first until their RBSU is set to PXE).
- If Step 4 shows node-8 still going straight to HTTP as `gPXE` (no undionly.kpxe step), re-check that dnsmasq actually restarted with the new config (`systemctl restart dnsmasq`; `dnsmasq --test`) — the handler does not fire because the play aborts at the BeeGFS task.
- After Task 3 passes, ship via `/gw:merge-it --skip-presentation` (GitGuardian advisory; `main` unprotected — squash-merge).
- To bring more G7 nodes into service later: set each node's RBSU to PXE off the 10G (IPL:1) via its iLO console, then power-cycle — the proxy now handles their gPXE.
