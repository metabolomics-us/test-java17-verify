# Cluster Monitoring Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stand up Prometheus + Grafana on the head with node_exporter fleet-wide, a Slurm exporter, and a BeeGFS textfile collector, giving live dashboards for node / Slurm / BeeGFS health — reachable by SSH tunnel, no campus exposure.

**Architecture:** Native rpm + systemd, Ansible-managed. `node_exporter` on all nodes (head/storage via the `common` role, compute via the Warewulf image). A new `monitoring` role on the head runs Prometheus (local TSDB, 30d), Grafana (localhost-only), `prometheus-slurm-exporter`, and a systemd timer that writes BeeGFS state into node_exporter's textfile collector. Prometheus scrapes everything over the `192.168.5.0/24` fabric.

**Tech Stack:** Ansible, Prometheus, Grafana, node_exporter, prometheus-slurm-exporter, BeeGFS `beegfs-ctl`, systemd, EL9/Rocky 9.

**Spec:** `docs/superpowers/specs/2026-06-22-cluster-monitoring-design.md`

**Conventions:** Work on branch `feat/cluster-monitoring`. No unit-test harness exists for infra — each task's "test" is an offline gate (YAML parse / `bash -n` / grep) that must fail before implementation and pass after, plus a live **exit criteria** run against the cluster. The head is reached as `root@128.120.143.172` with `-i /home/diego/.ssh/fiehnlab_cluster_ed25519`; branch commits reach the head via `git bundle` + `git fetch` (no cluster→GitHub push), as in prior plans. Compute node IPs map `kvm-node-N → 192.168.5.(19+N)` (nodes 1,3,4,5,6,8,9).

---

## File Structure

| File | Responsibility | Change |
|---|---|---|
| `ansible/group_vars/all/main.yml` | monitoring vars (ports, retention, version pins, vaulted Grafana pw ref) | modify |
| `ansible/group_vars/all/vault.yml` | `vault_grafana_admin_password` | modify (vault) |
| `ansible/roles/common/tasks/main.yml` | install + enable node_exporter on head/storage | modify |
| `ansible/roles/storage/tasks/main.yml` | open `:9100/tcp` in firewalld | modify |
| `scripts/ww-build-image.sh` | install + enable node_exporter in the compute image | modify |
| `ansible/roles/monitoring/` | **new role**: Prometheus, Grafana, slurm-exporter, BeeGFS textfile timer + provisioning | create |
| `ansible/roles/monitoring/tasks/main.yml` | orchestrates the four monitoring sub-files | create |
| `ansible/roles/monitoring/tasks/{prometheus,grafana,slurm_exporter,beegfs_textfile}.yml` | one concern each | create |
| `ansible/roles/monitoring/templates/*` | prometheus.yml, unit files, grafana datasource/dashboard provisioning, beegfs script | create |
| `ansible/site.yml` | add `monitoring` role to the head play | modify |
| `docs/runbooks/monitoring.md` | how to tunnel + what each dashboard shows | create |

---

## Task 1: Confirm package availability (reconnaissance — decides rpm vs binary)

**No code change. Resolves the spec's packaging unknowns before implementation.**

- [ ] **Step 1: Query the head for the four packages**

```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 '
  for p in golang-github-prometheus golang-github-prometheus-node-exporter grafana prometheus-slurm-exporter; do
    echo -n "$p -> "; dnf -q list --available "$p" 2>/dev/null | tail -1 || echo "NOT IN REPOS"
  done
  echo "--- EPEL enabled? ---"; dnf -q repolist 2>/dev/null | grep -iE "epel|grafana" || echo "no epel/grafana repo"'
```

- [ ] **Step 2: Record the decision**

For each component set `*_install_method` (in your head as you write the tasks): `rpm` if listed, else `binary` (download the upstream static release to `/usr/local/bin` + a templated unit). node_exporter and prometheus are almost always in EPEL; Grafana usually needs the Grafana repo; `prometheus-slurm-exporter` is the most likely `binary`. The tasks below template a unit file regardless, so the only branch is "dnf install" vs "get_url the binary". Add a group_var `node_exporter_version`, `slurm_exporter_version`, `prometheus_version` for the binary fallback URLs.

Expected: at minimum node_exporter + prometheus resolvable; note which need the binary path.

- [x] **RESOLVED (2026-06-22 recon):** EPEL enabled. **Prometheus** = rpm **`prometheus`** (3.11.2-1.el9; NOT `golang-github-prometheus`). **Grafana** = rpm **`grafana`** (10.2.6). **node_exporter** = **binary** (no rpm under any name) → download static release to `/usr/local/bin/node_exporter`, unit `ExecStart=/usr/local/bin/node_exporter`. **prometheus-slurm-exporter** = **binary** (no rpm) → `vpenso` GitHub release. GitHub egress works (HTTP 200), so binary downloads are fine. Use these decisions in Tasks 2/4/5/6 (ignore the `golang-github-*` rpm names in the draft snippets).

---

## Task 2: node_exporter on head + storage (common role)

**Files:**
- Modify: `ansible/roles/common/tasks/main.yml`
- Modify: `ansible/group_vars/all/main.yml`

- [ ] **Step 1: Add monitoring vars to group_vars**

In `ansible/group_vars/all/main.yml`, after the `beegfs_target_offline_timeout_secs` block, add:
```yaml
# ---- Monitoring (Prometheus + Grafana; see specs/2026-06-22-cluster-monitoring-design.md) ----
node_exporter_port: 9100
node_exporter_textfile_dir: /var/lib/node_exporter/textfile_collector
node_exporter_version: "1.8.2"   # upstream binary fallback if no rpm
prometheus_port: 9090
prometheus_retention: "30d"
prometheus_tsdb_path: /var/lib/prometheus
slurm_exporter_port: 9341
slurm_exporter_version: "0.20"   # vpenso/prometheus-slurm-exporter, binary fallback
grafana_port: 3000
grafana_bind_addr: "127.0.0.1"   # localhost only → SSH tunnel
```

- [ ] **Step 2: Write the gate (offline)**

```bash
cd /home/diego/Documents/Fiehnlab/cluster
grep -q 'node_exporter' ansible/roles/common/tasks/main.yml && echo FOUND || echo MISSING
```
Expected before implementation: `MISSING`.

- [ ] **Step 3: Append node_exporter tasks to the common role**

In `ansible/roles/common/tasks/main.yml`, append:
```yaml
# ---- node_exporter (Prometheus node metrics) ----
- name: node_exporter package
  ansible.builtin.dnf:
    name: golang-github-prometheus-node-exporter
    state: present
  register: ne_pkg
  failed_when: false   # binary fallback below if the rpm is unavailable

- name: node_exporter binary fallback (when no rpm)
  when: ne_pkg is failed or ne_pkg.rc is defined and ne_pkg.rc != 0
  block:
    - name: Download node_exporter static binary
      ansible.builtin.get_url:
        url: "https://github.com/prometheus/node_exporter/releases/download/v{{ node_exporter_version }}/node_exporter-{{ node_exporter_version }}.linux-amd64.tar.gz"
        dest: "/tmp/node_exporter-{{ node_exporter_version }}.tar.gz"
        mode: "0644"
    - name: Unpack node_exporter binary to /usr/local/bin
      ansible.builtin.unarchive:
        src: "/tmp/node_exporter-{{ node_exporter_version }}.tar.gz"
        dest: /usr/local/bin
        remote_src: true
        extra_opts: ["--strip-components=1", "--wildcards", "*/node_exporter"]
        creates: /usr/local/bin/node_exporter

- name: node_exporter textfile collector dir
  ansible.builtin.file:
    path: "{{ node_exporter_textfile_dir }}"
    state: directory
    mode: "0755"

- name: node_exporter systemd unit
  ansible.builtin.copy:
    dest: /etc/systemd/system/node_exporter.service
    mode: "0644"
    content: |
      [Unit]
      Description=Prometheus node_exporter
      After=network-online.target
      Wants=network-online.target
      [Service]
      ExecStart=/usr/bin/node_exporter --collector.textfile.directory={{ node_exporter_textfile_dir }}
      Restart=on-failure
      User=root
      [Install]
      WantedBy=multi-user.target
  notify: restart node_exporter

- name: node_exporter running
  ansible.builtin.systemd:
    name: node_exporter
    daemon_reload: true
    enabled: true
    state: started
```
Note: if the binary fallback path is used, change `ExecStart` to `/usr/local/bin/node_exporter`. Make the unit's `ExecStart` `{{ node_exporter_bin | default('/usr/bin/node_exporter') }}` and set `node_exporter_bin` from whichever path exists (add a `stat`/`set_fact` before the unit task).

- [ ] **Step 4: Add the handler**

In `ansible/roles/common/handlers/main.yml` (create if absent, with `---` header), add:
```yaml
- name: restart node_exporter
  ansible.builtin.systemd: { name: node_exporter, state: restarted }
```

- [ ] **Step 5: Gate passes (offline)**

```bash
grep -c 'node_exporter' ansible/roles/common/tasks/main.yml   # expect >=5
python3 -c "import yaml; yaml.safe_load(open('ansible/roles/common/tasks/main.yml')); yaml.safe_load(open('ansible/roles/common/handlers/main.yml')); print('YAML OK')"
```
Expected: count `>=5`, `YAML OK`.

- [ ] **Step 6: Commit**

```bash
git add ansible/roles/common/tasks/main.yml ansible/roles/common/handlers/main.yml ansible/group_vars/all/main.yml
git commit -m "feat(monitoring): node_exporter on head+storage via common role"
```

---

## Task 3: Open node_exporter port on storage firewalld

**Files:** Modify `ansible/roles/storage/tasks/main.yml`

- [ ] **Step 1: Gate (offline)**

```bash
grep -c '9100' ansible/roles/storage/tasks/main.yml   # expect 0 before
```

- [ ] **Step 2: Extend the existing firewalld loop**

In `ansible/roles/storage/tasks/main.yml`, find the task `Open BeeGFS service ports in firewalld (tcp+udp)` and add `- "{{ node_exporter_port }}/tcp"` to its `loop:` list (so Prometheus on the head can scrape storage `:9100`). Keep the existing 8003-8006 entries.

- [ ] **Step 3: Gate passes + commit**

```bash
grep -c '9100\|node_exporter_port' ansible/roles/storage/tasks/main.yml   # expect >=1
python3 -c "import yaml; yaml.safe_load(open('ansible/roles/storage/tasks/main.yml')); print('YAML OK')"
git add ansible/roles/storage/tasks/main.yml
git commit -m "feat(monitoring): open node_exporter :9100 on storage firewalld"
```

---

## Task 4: node_exporter in the Warewulf compute image

**Files:** Modify `scripts/ww-build-image.sh`, `scripts/test-ww-build-image.sh`

- [ ] **Step 1: Add the failing assertion to the image test**

In `scripts/test-ww-build-image.sh`, add a check (mirroring the existing `check` calls):
```bash
check "installs + enables node_exporter in the image" 'node_exporter' "$OUT"
```

- [ ] **Step 2: Run the test to confirm it fails**

```bash
cd /home/diego/Documents/Fiehnlab/cluster && bash scripts/test-ww-build-image.sh 2>&1 | tail -5
```
Expected: the new check FAILS.

- [ ] **Step 3: Add node_exporter to the image build**

In `scripts/ww-build-image.sh`, in the package install list (the `dnf --installroot` package line that includes `beegfs-client …`), add `golang-github-prometheus-node-exporter`. Then near the `systemctl enable munge slurmd …` line, add `node_exporter` to the enable list, and create the textfile dir + unit:
```bash
run mkdir -p "${CHROOT}/var/lib/node_exporter/textfile_collector"
write /etc/systemd/system/node_exporter.service <<'EOF'
[Unit]
Description=Prometheus node_exporter
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/bin/node_exporter --collector.textfile.directory=/var/lib/node_exporter/textfile_collector
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
```
(Use the script's existing `write`/`inchroot` helpers; match their style. If the rpm isn't in the image repos, install the static binary into the chroot's `/usr/bin`.)

- [ ] **Step 4: Test passes + bash syntax**

```bash
bash scripts/test-ww-build-image.sh 2>&1 | tail -5   # new check PASSES
bash -n scripts/ww-build-image.sh && echo "syntax OK"
```

- [ ] **Step 5: Commit**

```bash
git add scripts/ww-build-image.sh scripts/test-ww-build-image.sh
git commit -m "feat(monitoring): node_exporter in the Warewulf compute image"
```

---

## Task 5: monitoring role scaffold + Prometheus

**Files:** Create `ansible/roles/monitoring/tasks/main.yml`, `ansible/roles/monitoring/tasks/prometheus.yml`, `ansible/roles/monitoring/templates/prometheus.yml.j2`, `ansible/roles/monitoring/handlers/main.yml`

- [ ] **Step 1: Create the role orchestrator**

`ansible/roles/monitoring/tasks/main.yml`:
```yaml
---
- ansible.builtin.import_tasks: prometheus.yml
- ansible.builtin.import_tasks: slurm_exporter.yml
- ansible.builtin.import_tasks: beegfs_textfile.yml
- ansible.builtin.import_tasks: grafana.yml
```

- [ ] **Step 2: Create the Prometheus scrape-config template**

`ansible/roles/monitoring/templates/prometheus.yml.j2`:
```yaml
# {{ ansible_managed }}
global:
  scrape_interval: 15s
scrape_configs:
  - job_name: node
    static_configs:
      - targets:
{% for h in groups['cluster'] %}
          - "{{ hostvars[h].ansible_host | default(hostvars[h].inventory_hostname) }}:{{ node_exporter_port }}"
{% endfor %}
{% for n in [1,3,4,5,6,8,9] %}
          - "192.168.5.{{ 19 + n }}:{{ node_exporter_port }}"   # kvm-node-{{ n }} (compute)
{% endfor %}
  - job_name: slurm
    static_configs:
      - targets: ["127.0.0.1:{{ slurm_exporter_port }}"]
```

- [ ] **Step 3: Create the Prometheus install/config tasks**

`ansible/roles/monitoring/tasks/prometheus.yml`:
```yaml
---
- name: Prometheus package
  ansible.builtin.dnf: { name: prometheus, state: present }   # EPEL 'prometheus' 3.x (resolved in Task 1)

- name: Prometheus TSDB dir
  ansible.builtin.file:
    path: "{{ prometheus_tsdb_path }}"
    state: directory
    owner: prometheus
    group: prometheus
    mode: "0755"

- name: Prometheus scrape config
  ansible.builtin.template:
    src: prometheus.yml.j2
    dest: /etc/prometheus/prometheus.yml
    mode: "0644"
    validate: "promtool check config %s"
  notify: restart prometheus

- name: Prometheus retention/flags drop-in
  ansible.builtin.copy:
    dest: /etc/systemd/system/prometheus.service.d/override.conf
    mode: "0644"
    content: |
      [Service]
      ExecStart=
      ExecStart=/usr/bin/prometheus --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path={{ prometheus_tsdb_path }} --storage.tsdb.retention.time={{ prometheus_retention }} --web.listen-address=0.0.0.0:{{ prometheus_port }}
  notify: restart prometheus

- name: Prometheus running
  ansible.builtin.systemd:
    name: prometheus
    daemon_reload: true
    enabled: true
    state: started
```
Note: confirm the rpm's exact ExecStart/unit name (`prometheus` vs `prometheus.service`) in Task 1; adjust the `ExecStart=` override accordingly. Create the `.service.d` dir first with a `file:` task if the rpm doesn't.

- [ ] **Step 4: Handlers**

`ansible/roles/monitoring/handlers/main.yml`:
```yaml
---
- name: restart prometheus
  ansible.builtin.systemd: { name: prometheus, state: restarted }
- name: restart grafana
  ansible.builtin.systemd: { name: grafana-server, state: restarted }
- name: restart slurm_exporter
  ansible.builtin.systemd: { name: prometheus-slurm-exporter, state: restarted }
```

- [ ] **Step 5: Gate (offline)**

```bash
cd /home/diego/Documents/Fiehnlab/cluster
for f in ansible/roles/monitoring/tasks/main.yml ansible/roles/monitoring/tasks/prometheus.yml ansible/roles/monitoring/handlers/main.yml; do
  python3 -c "import yaml; yaml.safe_load(open('$f'))" && echo "OK $f"
done
```
Expected: `OK` for each.

- [ ] **Step 6: Commit**

```bash
git add ansible/roles/monitoring/
git commit -m "feat(monitoring): monitoring role + Prometheus (scrape config, 30d local TSDB)"
```

---

## Task 6: prometheus-slurm-exporter

**Files:** Create `ansible/roles/monitoring/tasks/slurm_exporter.yml`

- [ ] **Step 1: Create the slurm-exporter tasks (rpm with binary fallback)**

`ansible/roles/monitoring/tasks/slurm_exporter.yml`:
```yaml
---
- name: prometheus-slurm-exporter package
  ansible.builtin.dnf: { name: prometheus-slurm-exporter, state: present }
  register: slurmexp_pkg
  failed_when: false

- name: slurm-exporter binary fallback (when no rpm)
  when: slurmexp_pkg is failed or (slurmexp_pkg.rc is defined and slurmexp_pkg.rc != 0)
  block:
    - name: Download prometheus-slurm-exporter binary
      ansible.builtin.get_url:
        url: "https://github.com/vpenso/prometheus-slurm-exporter/releases/download/{{ slurm_exporter_version }}/prometheus-slurm-exporter"
        dest: /usr/local/bin/prometheus-slurm-exporter
        mode: "0755"
    - name: slurm-exporter unit (binary)
      ansible.builtin.copy:
        dest: /etc/systemd/system/prometheus-slurm-exporter.service
        mode: "0644"
        content: |
          [Unit]
          Description=Prometheus Slurm exporter
          After=slurmctld.service network-online.target
          [Service]
          ExecStart=/usr/local/bin/prometheus-slurm-exporter -listen-address=:{{ slurm_exporter_port }}
          Restart=on-failure
          [Install]
          WantedBy=multi-user.target

- name: slurm-exporter running
  ansible.builtin.systemd:
    name: prometheus-slurm-exporter
    daemon_reload: true
    enabled: true
    state: started
```
Note: the binary must run where `sinfo`/`squeue` work (the head, with Slurm in PATH). Confirm the release asset name in Task 1 (some versions ship a tarball, not a bare binary) and adjust the URL/unpack accordingly.

- [ ] **Step 2: Gate + commit**

```bash
python3 -c "import yaml; yaml.safe_load(open('ansible/roles/monitoring/tasks/slurm_exporter.yml')); print('YAML OK')"
git add ansible/roles/monitoring/tasks/slurm_exporter.yml
git commit -m "feat(monitoring): prometheus-slurm-exporter on the head"
```

---

## Task 7: BeeGFS textfile collector (script + timer)

**Files:** Create `ansible/roles/monitoring/templates/beegfs-metrics.sh.j2`, `ansible/roles/monitoring/tasks/beegfs_textfile.yml`

- [ ] **Step 1: Create the metrics script**

`ansible/roles/monitoring/templates/beegfs-metrics.sh.j2`:
```bash
#!/usr/bin/env bash
# {{ ansible_managed }} — emit BeeGFS health as Prometheus textfile metrics.
# Tolerates mgmtd/targets being down (never hangs; missing target → emitted as 0).
set -uo pipefail
OUT="{{ node_exporter_textfile_dir }}/beegfs.prom"
TMP="${OUT}.$$"
emit() { printf '%s\n' "$1" >> "$TMP"; }
: > "$TMP"
emit '# HELP beegfs_target_reachable 1 if target reachable (Online), else 0'
emit '# TYPE beegfs_target_reachable gauge'
emit '# HELP beegfs_target_consistency 0=Good 1=Needs-resync 2=Resyncing 3=unknown'
emit '# TYPE beegfs_target_consistency gauge'
for nt in storage meta; do
  timeout 15 beegfs-ctl --listtargets --nodetype="$nt" --state 2>/dev/null \
   | awk 'NR>2 && $1 ~ /^[0-9]+$/ {
       reach=($2=="Online")?1:0;
       c=3; if($3=="Good")c=0; else if($3=="Needs-resync")c=1; else if($3=="Resyncing")c=2;
       printf "beegfs_target_reachable{nodetype=\"%s\",target=\"%s\"} %d\n", nt, $1, reach;
       printf "beegfs_target_consistency{nodetype=\"%s\",target=\"%s\"} %d\n", nt, $1, c;
     }' nt="$nt" >> "$TMP"
done
mv -f "$TMP" "$OUT"
```
Note: verify the column order of `beegfs-ctl --listtargets --state` on this cluster (TargetID, Reachability, Consistency, NodeID) and adjust the `awk` field indexes if the installed version differs.

- [ ] **Step 2: Create the install tasks**

`ansible/roles/monitoring/tasks/beegfs_textfile.yml`:
```yaml
---
- name: BeeGFS metrics script
  ansible.builtin.template:
    src: beegfs-metrics.sh.j2
    dest: /usr/local/bin/beegfs-metrics.sh
    mode: "0755"

- name: BeeGFS metrics oneshot service
  ansible.builtin.copy:
    dest: /etc/systemd/system/beegfs-metrics.service
    mode: "0644"
    content: |
      [Unit]
      Description=Write BeeGFS health to node_exporter textfile collector
      [Service]
      Type=oneshot
      ExecStart=/usr/local/bin/beegfs-metrics.sh

- name: BeeGFS metrics timer (every 60s)
  ansible.builtin.copy:
    dest: /etc/systemd/system/beegfs-metrics.timer
    mode: "0644"
    content: |
      [Unit]
      Description=Run beegfs-metrics every 60s
      [Timer]
      OnBootSec=60
      OnUnitActiveSec=60
      [Install]
      WantedBy=timers.target

- name: BeeGFS metrics timer enabled
  ansible.builtin.systemd:
    name: beegfs-metrics.timer
    daemon_reload: true
    enabled: true
    state: started
```

- [ ] **Step 3: Gate + commit**

```bash
cd /home/diego/Documents/Fiehnlab/cluster
python3 -c "import yaml; yaml.safe_load(open('ansible/roles/monitoring/tasks/beegfs_textfile.yml')); print('YAML OK')"
git add ansible/roles/monitoring/tasks/beegfs_textfile.yml ansible/roles/monitoring/templates/beegfs-metrics.sh.j2
git commit -m "feat(monitoring): BeeGFS health via node_exporter textfile collector"
```

---

## Task 8: Grafana + provisioning

**Files:** Create `ansible/roles/monitoring/tasks/grafana.yml`, `ansible/roles/monitoring/templates/grafana-datasource.yml.j2`, `ansible/roles/monitoring/templates/grafana-dashboards.yml.j2`; add `vault_grafana_admin_password` to `ansible/group_vars/all/vault.yml`

- [ ] **Step 1: Add the vaulted admin password**

```bash
cd /home/diego/Documents/Fiehnlab/cluster/ansible
ansible-vault edit group_vars/all/vault.yml   # add: vault_grafana_admin_password: "<choose a strong pw>"
```

- [ ] **Step 2: Datasource provisioning template**

`ansible/roles/monitoring/templates/grafana-datasource.yml.j2`:
```yaml
# {{ ansible_managed }}
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    access: proxy
    url: http://127.0.0.1:{{ prometheus_port }}
    isDefault: true
```

- [ ] **Step 3: Dashboard provider template**

`ansible/roles/monitoring/templates/grafana-dashboards.yml.j2`:
```yaml
# {{ ansible_managed }}
apiVersion: 1
providers:
  - name: cluster
    folder: Cluster
    type: file
    options:
      path: /var/lib/grafana/dashboards
```

- [ ] **Step 4: Grafana tasks**

`ansible/roles/monitoring/tasks/grafana.yml`:
```yaml
---
- name: Grafana package
  ansible.builtin.dnf: { name: grafana, state: present }

- name: Grafana bind to localhost + admin password
  ansible.builtin.ini_file:
    path: /etc/grafana/grafana.ini
    section: "{{ item.s }}"
    option: "{{ item.o }}"
    value: "{{ item.v }}"
    mode: "0640"
  loop:
    - { s: server,   o: http_addr,       v: "{{ grafana_bind_addr }}" }
    - { s: server,   o: http_port,       v: "{{ grafana_port }}" }
    - { s: security, o: admin_password,  v: "{{ vault_grafana_admin_password }}" }
  notify: restart grafana

- name: Grafana provisioning dirs
  ansible.builtin.file:
    path: "{{ item }}"
    state: directory
    owner: grafana
    group: grafana
    mode: "0755"
  loop:
    - /etc/grafana/provisioning/datasources
    - /etc/grafana/provisioning/dashboards
    - /var/lib/grafana/dashboards

- name: Grafana datasource + dashboard providers
  ansible.builtin.template:
    src: "{{ item.src }}"
    dest: "{{ item.dest }}"
    mode: "0644"
  loop:
    - { src: grafana-datasource.yml.j2,  dest: /etc/grafana/provisioning/datasources/prometheus.yml }
    - { src: grafana-dashboards.yml.j2,  dest: /etc/grafana/provisioning/dashboards/cluster.yml }
  notify: restart grafana

- name: Fetch community dashboards (Node Exporter Full = 1860)
  ansible.builtin.get_url:
    url: "https://grafana.com/api/dashboards/1860/revisions/latest/download"
    dest: /var/lib/grafana/dashboards/node-exporter-full.json
    mode: "0644"
  register: dash_dl
  failed_when: false   # if offline, ship a bundled copy instead (see note)

- name: Grafana running
  ansible.builtin.systemd:
    name: grafana-server
    enabled: true
    state: started
```
Note: the Node Exporter Full JSON has a `${DS_PROMETHEUS}` datasource input — provisioned dashboards need the datasource UID substituted, or set `datasource: Prometheus` by name. If campus egress to grafana.com is unreliable, commit a vendored copy under `ansible/roles/monitoring/files/` and `copy:` it instead of `get_url`. A simple BeeGFS dashboard JSON (panels for `beegfs_target_reachable`, `beegfs_target_consistency`) should be authored and shipped in `files/` too.

- [ ] **Step 5: Gate + commit**

```bash
cd /home/diego/Documents/Fiehnlab/cluster
python3 -c "import yaml; yaml.safe_load(open('ansible/roles/monitoring/tasks/grafana.yml')); print('YAML OK')"
git add ansible/roles/monitoring/ ansible/group_vars/all/vault.yml
git commit -m "feat(monitoring): Grafana (localhost) + datasource/dashboard provisioning"
```

---

## Task 9: Wire the monitoring role into site.yml

**Files:** Modify `ansible/site.yml`

- [ ] **Step 1: Add the role to the head play**

In `ansible/site.yml`, the head play `roles:` becomes:
```yaml
  roles:
    - head
    - monitoring
```

- [ ] **Step 2: Gate + commit**

```bash
cd /home/diego/Documents/Fiehnlab/cluster
python3 -c "import yaml; list(yaml.safe_load_all(open('ansible/site.yml'))); print('YAML OK')"
git add ansible/site.yml
git commit -m "feat(monitoring): add monitoring role to the head play"
```

---

## Task 10: Live deploy + exit criteria

**Operator-assisted (live). Bundle the branch to the head first (as in prior plans).**

- [ ] **Step 1: Bundle + fetch the branch on the head**

```bash
cd /home/diego/Documents/Fiehnlab/cluster
git bundle create /tmp/monitoring.bundle feat/cluster-monitoring
scp -i /home/diego/.ssh/fiehnlab_cluster_ed25519 /tmp/monitoring.bundle root@128.120.143.172:/tmp/
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'cd /root/cluster && git fetch /tmp/monitoring.bundle feat/cluster-monitoring && git checkout -B feat/cluster-monitoring FETCH_HEAD && git log --oneline -1'
```

- [ ] **Step 2: Deploy node_exporter (common) to head + storage, and the monitoring role to the head**

```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'cd /root/cluster/ansible && ansible-playbook site.yml --limit head,storage 2>&1 | tail -30'
```
Expected: `failed=0` for head + both storage nodes. (Head play re-renders dnsmasq, but `ksinstall` is gated off → safe.)

- [ ] **Step 3: Install node_exporter on the running compute nodes (live; image covers future reboots)**

```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 '
  for n in 1 3 4 5 6 8 9; do ip="192.168.5.$((19+n))";
    ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new root@$ip \
      "dnf -y install golang-github-prometheus-node-exporter >/dev/null 2>&1 || true;
       mkdir -p /var/lib/node_exporter/textfile_collector;
       systemctl enable --now node_exporter 2>&1 | tail -1; systemctl is-active node_exporter" 2>&1 | tr "\n" " "; echo " <- kvm-node-$n";
  done'
```
Expected: `active` on each. (Rebuilding the Warewulf image — `scripts/ww-build-image.sh` — bakes it in for future reprovisions; do that as a follow-up, not required for this verification.)

- [ ] **Step 4: Exit criteria — Prometheus targets all UP**

```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'curl -s http://127.0.0.1:9090/api/v1/targets | python3 -c "import sys,json; d=json.load(sys.stdin); [print(t[\"labels\"][\"job\"], t[\"scrapeUrl\"], t[\"health\"]) for t in d[\"data\"][\"activeTargets\"]]"'
```
Expected: 10 `node` targets + 1 `slurm` target, all `health=up`.

- [ ] **Step 5: Exit criteria — Slurm + BeeGFS metrics present**

```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 '
  echo "--- slurm ---"; curl -s http://127.0.0.1:9341/metrics | grep -E "^slurm_" | head -5
  echo "--- beegfs textfile ---"; cat /var/lib/node_exporter/textfile_collector/beegfs.prom
  echo "--- beegfs in prometheus ---"; curl -s "http://127.0.0.1:9090/api/v1/query?query=beegfs_target_reachable" | python3 -c "import sys,json;print(json.load(sys.stdin)[\"data\"][\"result\"])"'
```
Expected: `slurm_*` metrics; `beegfs.prom` shows `beegfs_target_reachable` =1 for targets 101/201/1/2 and `beegfs_target_consistency` =0 (Good); Prometheus returns the beegfs series.

- [ ] **Step 6: Exit criteria — Grafana via SSH tunnel**

From the workstation:
```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 -L 3000:localhost:3000 -N -f root@128.120.143.172
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:3000/api/health   # expect 200
```
Then open `http://localhost:3000` in a browser, log in as `admin` (vault password), confirm the Node Exporter Full + Slurm + BeeGFS dashboards render with live data. Kill the tunnel when done (`pkill -f 'ssh.*3000:localhost:3000'`).

- [ ] **Step 7: Exit criteria — idempotent re-run**

```bash
ssh -i /home/diego/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172 \
  'cd /root/cluster/ansible && ansible-playbook site.yml --limit head,storage 2>&1 | tail -6'
```
Expected: `failed=0`; minimal/zero `changed` and no spurious service restarts.

---

## Task 11: Runbook + ship

**Files:** Create `docs/runbooks/monitoring.md`

- [ ] **Step 1: Write the runbook**

Document: the SSH-tunnel command, Grafana URL/login, what each dashboard shows, where Prometheus/TSDB live, how to add a scrape target, and the note that compute node_exporter is baked into the Warewulf image (rebuild to update). Keep it short and operational.

- [ ] **Step 2: Commit + ship**

```bash
git add docs/runbooks/monitoring.md
git commit -m "docs(monitoring): runbook (SSH tunnel, dashboards, scrape targets)"
```
Then ship via `/gw:merge-it --skip-presentation` (GitGuardian advisory; `main` unprotected — squash-merge).

---

## Notes for the implementer

- **Packaging branch (Task 1) gates everything** — resolve rpm-vs-binary for node_exporter / prometheus / grafana / slurm-exporter before Tasks 2/5/6/8; the tasks template units either way, so only the install step branches.
- **Monitoring must not depend on BeeGFS** — Prometheus TSDB is on the head's local disk; the BeeGFS script uses `timeout` and never blocks.
- **Restarting beegfs-mgmtd is not part of this work**, but recall (memory) that an mgmtd restart briefly stalls head SSH; nothing here restarts it.
- **Compute coverage** is live-installed now + baked into the image for persistence; a Warewulf image rebuild is the durable path (follow-up, not blocking).
- **Alerting is out of scope** — a later plan adds Alertmanager + a channel.
