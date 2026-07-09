# Step 08: Repair and Ongoing Health

This step covers the three main ongoing operational tools: node reprovisioning, automated
health checking (with cron), and drift detection. It also includes a quick-reference
failure-mode table.

---

## Reprovision a compute node

Reprovisioning wipes a node's local NVMe and re-images it from scratch. Use this when
a node's local state is corrupt, when you want to verify the "cattle not pets" model, or
after a hardware swap. This is **destructive** — all data on the node's local NVMe is lost.
Job data on BeeGFS (`/scratch`, `/home`) is not affected.

**Run from: workstation** (needs IPMI for the `reboot=ipmi` method).

```bash
# Run from: workstation
IPMI_USER=<user> IPMI_PASSWORD='<pass>' \
  ansible-playbook ansible/playbooks/reprovision.yml \
  -e node=kvm-node-N \
  -e confirm=yes \
  -e reboot=ipmi
```

The `reboot` variable controls how the node is rebooted:

| Value | Behavior |
|-------|----------|
| `ipmi` | IPMI power cycle via `ipmitool -I lanplus` (recommended; works even if the OS is unresponsive) |
| `ssh` | `ssh root@<node> reboot` (requires the node to be SSH-reachable) |
| `none` | Skips the reboot step — you power-cycle the node manually |

The playbook calls `scripts/reprovision-node.sh` on the head, which:
1. Drains the node in Slurm and waits for running jobs to finish.
2. Forces a one-time PXE boot via IPMI (or SSH/manual, per `REBOOT`).
3. Power-cycles the node.
4. Warewulf serves the golden image; the ignition overlay re-initializes swap and `/scratch/local`.
5. The node boots, `slurmd` contacts `slurmctld`, and the node returns to `idle`.

Verify the node is back:

```bash
# Run from: head
sinfo -n kvm-node-N
# Expected: idle
```

---

## Automated health check

`playbooks/health-check.yml` is designed to run from cron on the head. It snapshots all
node states, classifies each one (idle/allocated/drained/not-responding), auto-resumes
nodes that are safely resumable (e.g. drained with no jobs and still reachable), restarts
`slurmd` on nodes that are not-responding but still reachable via SSH, and exits non-zero
if any node needs manual attention.

Run it manually at any time:

```bash
# Run from: head
cd /root/cluster/ansible
ansible-playbook playbooks/health-check.yml
```

### Set up the cron job on the head

Add the following to root's crontab on the head:

```bash
# Run from: head
crontab -e
```

Add this line (runs every 15 minutes):

```
*/15 * * * * cd /root/cluster/ansible && ansible-playbook playbooks/health-check.yml >> /var/log/cluster-health.log 2>&1
```

Create the log file so cron can append to it:

```bash
# Run from: head
touch /var/log/cluster-health.log
```

The playbook exits non-zero if any node needs manual attention; cron will send mail to
root if mail is configured. To also alert via Prometheus/Alertmanager, scrape the exit
code from the log or add a node_exporter textfile metric.

---

## Drift check

`playbooks/drift-check.yml` is a report-only playbook that compares the live state of
all managed nodes against what Ansible expects. It does not make any changes.

```bash
# Run from: head
cd /root/cluster/ansible
ansible-playbook playbooks/drift-check.yml
```

Run drift-check after any manual change (emergency `nmcli`, manual `dnf install`, etc.)
to confirm the system has not diverged from the declared state. Schedule it weekly in
cron to catch configuration decay:

```
0 6 * * 1 cd /root/cluster/ansible && ansible-playbook playbooks/drift-check.yml >> /var/log/cluster-drift.log 2>&1
```

---

## Failure-mode quick reference

| Symptom | First check | Resolution |
|---------|-------------|------------|
| Node won't PXE-boot (boots local disk or hangs) | BIOS boot order | Enter RBSU (G7: F9 at POST) and move the 10G NIC to boot position 1; or force one-time PXE boot: `ipmitool -I lanplus -H 192.168.40.<19+N> -U <user> -E chassis bootdev pxe` then reset the node: `IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh reset N` (raw fallback: `ipmitool -I lanplus -H 192.168.40.<19+N> -U <user> -E chassis power cycle`) |
| Node shows `down` or `drain` in `sinfo` | `sinfo -N -l` for reason field | Run `ansible-playbook playbooks/health-check.yml` — it auto-resumes safe cases. For persistent drain investigate the reason: `scontrol show node kvm-node-N` |
| Node not-responding but VM is up | slurmd or munge stopped | `ssh root@kvm-node-N systemctl restart munge slurmd` — or let health-check.yml do it automatically |
| BeeGFS storage target offline / `needs-resync` | `beegfs-ctl --listtargets --nodetype=storage --state` | Power the affected storage node back on; BeeGFS self-heals the buddy pair within minutes. See `docs/runbooks/operations.md` for the full storage HA procedure |
| Slurm accounting missing / `sacct` empty | `systemctl is-active slurmdbd` on head | Restart slurmdbd; check MariaDB: `systemctl is-active mariadb` |
| ECR pull failures (401 Unauthorized) | Token age | `ecr-login` on the head to refresh the token (valid 12 hours); optionally add a cron: `0 */8 * * * /usr/local/bin/ecr-login` |
| Head node needs rebuild (disaster) | Nothing left to check | Kickstart `provision/kickstart/head-kvm-node-12.ks` → restore munge.key + MariaDB dump from `/mnt/beegfs/admin/backups/` → `ansible-playbook site.yml --limit head` → `scripts/ww-build-image.sh` → `scripts/ww-register-nodes.sh`. Compute and storage nodes remain unaffected during head rebuild. |

---

## Further reference

- `docs/runbooks/operations.md` — full day-2 operations (patch compute image, add users, ECR, backups, security posture).
- `docs/runbooks/drills.md` — validation drill procedures with results log.
- `docs/runbooks/monitoring.md` — Grafana dashboard access, alert thresholds, SSH tunnel setup.
- `docs/architecture.md` — full topology and design rationale.
