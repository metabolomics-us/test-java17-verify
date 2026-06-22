# PXE Kickstart Installer Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Install Rocky 9 on the stateful storage nodes (kvm-node-10/11) **fully remotely** — no virtual media — by serving a MAC-gated Rocky netboot installer over the head's existing iPXE/proxyDHCP, triggered by a one-time `ipmitool` PXE override.

**Architecture:** The head's dnsmasq already chainloads BIOS clients to real iPXE and hands them a MAC/arch-gated boot file. Add a `ksinstall` MAC tag for the storage nodes that routes them to a new `rocky-install.ipxe` (boots the Rocky netboot kernel/initrd over HTTP with `inst.ks=…/ks/${mac:hexhyp}.ks`), instead of the Warewulf compute path. A durable head HTTP service on `/srv/provision/` serves the installer images + per-node kickstarts. One-time `ipmitool chassis bootdev pxe` + power-cycle triggers each install; disk-first boot order prevents reinstall loops.

**Tech Stack:** dnsmasq proxyDHCP + iPXE, Rocky 9 netboot (`images/pxeboot/{vmlinuz,initrd.img}`), kickstart, Ansible (head role), `python3 -m http.server` (systemd unit), `ipmitool` (BMCs 192.168.40.29/.30, G7 creds), the cluster SSH key (head).

**Spec:** `docs/superpowers/specs/2026-06-18-pxe-kickstart-installer-design.md`

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `ansible/roles/head/templates/dnsmasq-proxy.conf.j2` | proxyDHCP boot routing | add `ksinstall` MAC tags + Rocky-installer `pxe-service`; exclude `ksinstall` from the stage-2 line |
| `ansible/roles/head/templates/rocky-install.ipxe.j2` | iPXE script booting the Rocky installer | **create** |
| `ansible/roles/head/templates/install-assets-http.service.j2` | systemd unit serving `/srv/provision` | **create** |
| `ansible/roles/head/tasks/pxe-install.yml` | dirs, HTTP service, fetch installer images, stage iPXE script | **create** |
| `ansible/roles/head/tasks/main.yml` | head role task order | import `pxe-install.yml` after `warewulf.yml` |
| `ansible/render-kickstarts.yml` | render per-node kickstarts | repoint dest to `/srv/provision/ks/<mac>.ks` |

Offline tasks (1–3) are grep/`bash -n`/jinja-gated; live tasks (4–5) deploy + install, driven directly (head access + `ipmitool`). No unit-test harness — gates are offline checks then live exit criteria. After Task 5, the storage-tier plan (`2026-06-18-beegfs-storage-tier.md`) resumes at **Stage 2** unchanged.

---

## Task 1: MAC-gate the storage nodes to the Rocky installer (dnsmasq, offline)

**Files:**
- Modify: `ansible/roles/head/templates/dnsmasq-proxy.conf.j2`

- [ ] **Step 1: Confirm absent (gate "fails")**

```bash
grep -c -E 'ksinstall' ansible/roles/head/templates/dnsmasq-proxy.conf.j2
```
Expected: `0`.

- [ ] **Step 2: Add the `ksinstall` MAC tags after the `bios` match**

In `ansible/roles/head/templates/dnsmasq-proxy.conf.j2`, find:
```
dhcp-match=set:bios,option:client-arch,0
```
and add immediately after it:
```
# Stateful-install MACs (the storage nodes): route them to the Rocky 9 unattended installer
# instead of the Warewulf compute path. Only fires on a boot that is explicitly PXE-overridden
# (ipmitool chassis bootdev pxe); disk-first BIOS order means normal boots go to disk.
{% for h in groups['storage'] %}
dhcp-mac=set:ksinstall,{{ hostvars[h].storage_10g_mac }}
{% endfor %}
```

- [ ] **Step 3: Add the Rocky-installer pxe-service and exclude ksinstall from stage-2**

In the same file, find:
```
pxe-service=tag:ipxe,tag:!gpxe,x86PC,"Warewulf iPXE (BIOS stage-2)",warewulf-stage2.ipxe
```
and replace that single line with:
```
# Stateful install: BIOS real-iPXE tagged ksinstall boots the Rocky 9 installer script.
pxe-service=tag:ipxe,tag:!gpxe,tag:ksinstall,x86PC,"Rocky 9 installer",rocky-install.ipxe
# Compute stage-2: everyone else (not ksinstall) takes the Warewulf chain script.
pxe-service=tag:ipxe,tag:!gpxe,tag:!ksinstall,x86PC,"Warewulf iPXE (BIOS stage-2)",warewulf-stage2.ipxe
```

- [ ] **Step 4: Verify (gate "passes")**

```bash
grep -cE 'ksinstall' ansible/roles/head/templates/dnsmasq-proxy.conf.j2   # expect 3 (1 dhcp-mac loop + 2 pxe-service)
grep -nE 'dhcp-mac=set:ksinstall|tag:ksinstall,x86PC|tag:!ksinstall,x86PC' ansible/roles/head/templates/dnsmasq-proxy.conf.j2
python3 -c "import jinja2; jinja2.Environment().parse(open('ansible/roles/head/templates/dnsmasq-proxy.conf.j2').read()); print('JINJA OK')"
```
Expected: count `3`; the three matching lines; `JINJA OK`.

- [ ] **Step 5: Commit**

```bash
git add ansible/roles/head/templates/dnsmasq-proxy.conf.j2
git commit -m "feat(head): MAC-gate stateful nodes to a Rocky 9 PXE installer (ksinstall)"
```

---

## Task 2: iPXE installer script + HTTP service unit templates (offline)

**Files:**
- Create: `ansible/roles/head/templates/rocky-install.ipxe.j2`
- Create: `ansible/roles/head/templates/install-assets-http.service.j2`

- [ ] **Step 1: Create `rocky-install.ipxe.j2`** with exactly:
```
#!ipxe
# {{ ansible_managed }}
# Stateful-node Rocky 9 unattended installer. Reached ONLY by MACs tagged ksinstall
# (see dnsmasq-proxy.conf). Per-node kickstart resolved by the booting NIC's MAC.
echo Booting Rocky 9 installer for ${net0/mac} (kickstart ${mac:hexhyp}.ks) ...
kernel http://{{ head_ip }}:8000/rocky9/vmlinuz inst.ks=http://{{ head_ip }}:8000/ks/${mac:hexhyp}.ks ip=dhcp inst.text
initrd http://{{ head_ip }}:8000/rocky9/initrd.img
boot
```

- [ ] **Step 2: Create `install-assets-http.service.j2`** with exactly:
```
# {{ ansible_managed }}
[Unit]
Description=Cluster install-assets HTTP (kickstarts + Rocky 9 installer images)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/python3 -m http.server 8000 --bind {{ head_ip }} --directory /srv/provision
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

- [ ] **Step 3: Verify (gate)**

```bash
python3 -c "import jinja2; [jinja2.Environment().parse(open(f).read()) for f in ['ansible/roles/head/templates/rocky-install.ipxe.j2','ansible/roles/head/templates/install-assets-http.service.j2']]; print('JINJA OK')"
grep -q 'http://{{ head_ip }}:8000/ks/${mac:hexhyp}.ks' ansible/roles/head/templates/rocky-install.ipxe.j2 && echo "ipxe ks URL OK"
grep -q -- '--directory /srv/provision' ansible/roles/head/templates/install-assets-http.service.j2 && echo "unit root OK"
```
Expected: `JINJA OK`, `ipxe ks URL OK`, `unit root OK`.

- [ ] **Step 4: Commit**

```bash
git add ansible/roles/head/templates/rocky-install.ipxe.j2 ansible/roles/head/templates/install-assets-http.service.j2
git commit -m "feat(head): Rocky installer iPXE script + install-assets HTTP service templates"
```

---

## Task 3: head-role pxe-install tasks + repoint render play (offline)

**Files:**
- Create: `ansible/roles/head/tasks/pxe-install.yml`
- Modify: `ansible/roles/head/tasks/main.yml`
- Modify: `ansible/render-kickstarts.yml`

- [ ] **Step 1: Create `ansible/roles/head/tasks/pxe-install.yml`** with exactly:
```yaml
---
# Stateful-node PXE install assets: HTTP service + Rocky 9 netboot images + iPXE script.
# Per-node kickstarts are rendered into /srv/provision/ks/ by ansible/render-kickstarts.yml.
- name: Install-assets dirs
  ansible.builtin.file:
    path: "{{ item }}"
    state: directory
    mode: "0755"
  loop:
    - /srv/provision
    - /srv/provision/ks
    - /srv/provision/rocky9

- name: Stage Rocky 9 netboot installer images
  ansible.builtin.get_url:
    url: "https://dl.rockylinux.org/pub/rocky/9/BaseOS/x86_64/os/images/pxeboot/{{ item }}"
    dest: "/srv/provision/rocky9/{{ item }}"
    mode: "0644"
  loop:
    - vmlinuz
    - initrd.img

- name: Rocky installer iPXE script in the TFTP root
  ansible.builtin.template:
    src: rocky-install.ipxe.j2
    dest: /var/lib/tftpboot/rocky-install.ipxe
    mode: "0644"

- name: install-assets HTTP service unit
  ansible.builtin.template:
    src: install-assets-http.service.j2
    dest: /etc/systemd/system/install-assets-http.service
    mode: "0644"
  notify: restart install-assets-http

- name: install-assets HTTP service enabled + running
  ansible.builtin.systemd:
    name: install-assets-http
    daemon_reload: true
    enabled: true
    state: started
```

- [ ] **Step 2: Add the `restart install-assets-http` handler**

In `ansible/roles/head/handlers/main.yml`, append:
```yaml
- name: restart install-assets-http
  ansible.builtin.systemd: { name: install-assets-http, daemon_reload: true, state: restarted }
```

- [ ] **Step 3: Import `pxe-install.yml` after `warewulf.yml`**

In `ansible/roles/head/tasks/main.yml`, change:
```yaml
- ansible.builtin.import_tasks: warewulf.yml
- ansible.builtin.import_tasks: beegfs.yml
```
to:
```yaml
- ansible.builtin.import_tasks: warewulf.yml
- ansible.builtin.import_tasks: pxe-install.yml
- ansible.builtin.import_tasks: beegfs.yml
```

- [ ] **Step 4: Repoint the render play to `/srv/provision/ks/<mac>.ks`**

Replace the body of `ansible/render-kickstarts.yml` with exactly:
```yaml
---
# Render per-node stateful kickstarts to the head's HTTP-served install-assets dir.
# hosts: storage + connection: local renders each node's file with THAT node's vars,
# executed on the head. Names files by 10G MAC (hexhyp) to match iPXE's ${mac:hexhyp}.
# Usage (on the head, after the head role created /srv/provision/ks): ansible-playbook render-kickstarts.yml
- name: Render storage-node kickstarts into /srv/provision/ks
  hosts: storage
  connection: local
  gather_facts: false
  tasks:
    - name: Render {{ inventory_hostname }} kickstart (MAC-named)
      ansible.builtin.template:
        src: "{{ playbook_dir }}/../provision/kickstart/storage-node.ks.j2"
        dest: "/srv/provision/ks/{{ storage_10g_mac | replace(':', '-') }}.ks"
        mode: "0644"
```

- [ ] **Step 5: Verify (gate)**

```bash
python3 -c "import yaml; [yaml.safe_load(open(f)) for f in ['ansible/roles/head/tasks/pxe-install.yml','ansible/roles/head/tasks/main.yml','ansible/roles/head/handlers/main.yml','ansible/render-kickstarts.yml']]; print('YAML OK')"
grep -q 'import_tasks: pxe-install.yml' ansible/roles/head/tasks/main.yml && echo "import OK"
grep -q 'restart install-assets-http' ansible/roles/head/handlers/main.yml && echo "handler OK"
grep -q '/srv/provision/ks/{{ storage_10g_mac' ansible/render-kickstarts.yml && echo "render dest OK"
```
Expected: `YAML OK`, `import OK`, `handler OK`, `render dest OK`.

- [ ] **Step 6: Commit**

```bash
git add ansible/roles/head/tasks/pxe-install.yml ansible/roles/head/tasks/main.yml ansible/roles/head/handlers/main.yml ansible/render-kickstarts.yml
git commit -m "feat(head): pxe-install tasks (HTTP svc, Rocky images, iPXE script) + MAC-named kickstart render"
```

---

## Task 4: Deploy to the head + verify assets served (live)

- [ ] **Step 1: Bundle the branch to the head**

```bash
git bundle create /tmp/pxe.bundle feat/beegfs-storage-tier
scp -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no /tmp/pxe.bundle root@128.120.143.172:/root/cluster/
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 \
  'cd /root/cluster && git fetch /root/cluster/pxe.bundle feat/beegfs-storage-tier && git checkout -B feat/beegfs-storage-tier FETCH_HEAD && git log --oneline -1'
```

- [ ] **Step 2: Stop the old transient server, run the head play, render kickstarts**

The old transient `ks-http` (started ad-hoc earlier) binds the same `192.168.5.31:8000` as the new `install-assets-http` unit — stop it FIRST or the unit fails with "address in use". Egress is confirmed from the head, so the full head play runs (templates dnsmasq, runs `pxe-install.yml`, fires the dnsmasq + http handlers). Then render the MAC-named kickstarts:
```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  systemctl stop ks-http 2>/dev/null; systemctl reset-failed ks-http 2>/dev/null; true
  cd /root/cluster/ansible &&
  ansible-playbook site.yml --limit head 2>&1 | tail -20 &&
  ansible-playbook render-kickstarts.yml 2>&1 | tail -8'
```
Expected: `install-assets-http` starts cleanly (port free); head play `failed=0` (if it aborts before `pxe-install.yml` on a transient repo blip, fall back to a targeted play that templates `dnsmasq-proxy.conf.j2` + `import_tasks: roles/head/tasks/pxe-install.yml` run from the role dir); render play `failed=0`.

- [ ] **Step 3: Verify assets, dnsmasq, iPXE script**

```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  echo "=== http service ==="; systemctl is-active install-assets-http
  echo "=== assets present ==="; ls -l /srv/provision/rocky9/ /srv/provision/ks/
  echo "=== dnsmasq has ksinstall + installer pxe-service ==="; grep -nE "ksinstall" /etc/dnsmasq.d/warewulf-proxy.conf
  echo "=== tftp iPXE script ==="; head -1 /var/lib/tftpboot/rocky-install.ipxe; grep -c "kernel http" /var/lib/tftpboot/rocky-install.ipxe
  echo "=== dnsmasq --test + restart ==="; dnsmasq --test && systemctl restart dnsmasq && systemctl is-active dnsmasq
  echo "=== served reachability from .5 fabric ==="; ssh -o BatchMode=yes -o StrictHostKeyChecking=no root@192.168.5.27 "curl -sS -o /dev/null -w \"vmlinuz %{http_code}\n\" --max-time 8 http://192.168.5.31:8000/rocky9/vmlinuz"'
```
Expected: `install-assets-http` active; `vmlinuz`+`initrd.img` in `/srv/provision/rocky9/`; two `<mac>.ks` files in `/srv/provision/ks/`; the three `ksinstall` directives; iPXE script has `#!ipxe` + a `kernel http` line; `dnsmasq: syntax check OK.` + `active`; `vmlinuz 200` from a compute node.

- [ ] **Step 4: Commit any deploy-only artifact**

If a targeted fallback play was created on the head, do not commit it (head-local). No repo change in this task.

---

## Task 5: Install node-10 / node-11 via one-time PXE (live, destructive)

**Destructive:** wipes each node's `sda` (OS) — intended (they were never configured). `nvme0n1` untouched. BMCs `192.168.40.29/.30`, user `diego`, G7 password (ask operator; never store). Both nodes are legacy BIOS (confirmed).

- [ ] **Step 1: Confirm BIOS boot order is disk-first (loop safety)**

Ask the operator to confirm each node's BIOS boot order tries the local disk before network (so only the one-time override below triggers PXE). If unknown/PXE-first: after install, remove the node's `ksinstall` tag (documented fallback) — but disk-first is the intended config.

- [ ] **Step 2: One-time PXE override + power-cycle (per node)**

From the workstation (operator supplies the iLO/BMC password):
```bash
export IPMI_PASSWORD='<G7 BMC password>'
for bmc in 192.168.40.29 192.168.40.30; do
  ipmitool -I lanplus -H "$bmc" -U diego -E chassis bootdev pxe        # ONE-TIME (not persistent)
  ipmitool -I lanplus -H "$bmc" -U diego -E chassis power reset
  echo "PXE-install triggered: $bmc"
done
unset IPMI_PASSWORD
```

- [ ] **Step 3: Watch the install on the head logs (proxyDHCP serves the installer)**

```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  for _ in $(seq 1 40); do journalctl -u dnsmasq --since "5 min ago" --no-pager | grep -qiE "rocky-install.ipxe|0c:c4:7a:78:a4:b7|0c:c4:7a:7c:35:5d" && break; sleep 6; done
  echo "=== installer fetched (expect rocky-install.ipxe + vmlinuz/initrd over tftp/http) ==="
  journalctl -u dnsmasq --since "8 min ago" --no-pager | grep -iE "0c:c4:7a:78:a4:b7|0c:c4:7a:7c:35:5d|rocky-install" | tail -20'
```
Expected: each storage MAC requests boot and is sent `undionly.kpxe` then `rocky-install.ipxe`; the install proceeds (kernel/initrd pulled over HTTP). Optionally watch SOL via `ipmitool ... sol activate` from the workstation.

- [ ] **Step 4: Exit criteria — nodes installed + SSH works**

Installs are unattended (~5–15 min incl. package pull). After each reboots, from the head:
```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -o StrictHostKeyChecking=no root@128.120.143.172 '
  for ip in 192.168.5.29 192.168.5.30; do
    echo -n "$ip: "; ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
      root@$ip "hostname; cat /etc/rocky-release; lsblk -dno NAME,SIZE | tr \"\n\" \" \"; echo" 2>&1 | tr "\n" " "; echo
  done'
```
Expected: each node returns its hostname, `Rocky Linux release 9.x`, and `sda` (OS) + `nvme0n1` (untouched) present. (If the head can't key-auth a fresh node, run the SSH from the workstation with `-i /home/diego/.ssh/fiehnlab_cluster_ed25519`.)

- [ ] **Step 5: Record outcome + hand off to the storage-tier plan**

Note in the PR / memory: stateful nodes now install unattended via PXE (one-time `ipmitool bootdev pxe`); node-10/11 are on Rocky 9. **Resume `docs/superpowers/plans/2026-06-18-beegfs-storage-tier.md` at Stage 2** (run the `storage` role → buddy mirror → enable clients → smoke test).

---

## Ship

This PXE-installer work + the storage tier ship together once the storage smoke test passes (per the storage-tier plan), via `/gw:merge-it --skip-presentation` (GitGuardian advisory; `main` unprotected — squash-merge). Both live on branch `feat/beegfs-storage-tier`.

---

## Notes for the implementer

- Tasks 1–3 offline (subagent-friendly); Tasks 4–5 live (head + `ipmitool`), driven directly.
- The `ksinstall` capability is **persistent** but only fires on a boot explicitly PXE-overridden via `ipmitool chassis bootdev pxe` (one-time). Normal boots go to disk → no reinstall loop.
- The `%pre` MAC guard inside each kickstart is the second safety net: booting the wrong node's kickstart aborts before any wipe.
- If the head play aborts before reaching `pxe-install.yml` (transient repo blip), deploy with a targeted play on the head that templates `dnsmasq-proxy.conf.j2` + `import_tasks: roles/head/tasks/pxe-install.yml` (run from the role dir so template `src` resolves), then `dnsmasq --test && systemctl restart dnsmasq`.
- node-11 currently shows network-down but BMC-on; the power-cycle in Task 5 boots it into the installer regardless.
