# Operations runbook — the §5.6 maintenance model

## Patch OS / add software to ALL compute nodes
    wwctl image exec rocky9 -- dnf -y update            # or install <pkg>  (WW 4.7 = `image`, not `container`)
    scontrol reboot nextstate=resume ASAP kvm-node-[1,3-6,8],kvm-node-9
No per-node SSH, ever.

## Add a compute node (e.g. kvm-node-7 returns)
1. Get its PXE MAC (BIOS or watch `journalctl -u dhcpd -f` during a PXE attempt).
2. Add a proposed row to `inventory/macs.csv`, commit.
3. `GATEWAY=<gw> ./scripts/ww-register-nodes.sh` (idempotent; or single `wwctl node add ...`).
4. Set BIOS to PXE-first, boot. Node appears in `sinfo`.
5. Add it to `NodeName=`/partitions in `ansible/roles/head/templates/slurm.conf.j2`,
   re-run `ansible-playbook site.yml --limit head`, `scontrol reconfigure`.

## Add a user
1. Append to `cluster_users` in `ansible/group_vars/all/main.yml` — `{name, uid, comment, pubkey}`.
   Use a unique, **stable** uid (≥1000); BeeGFS file ownership depends on it being identical fleet-wide. Commit.
2. `ansible-playbook site.yml --tags common` — creates the group + user (fixed uid/gid) + authorized key on
   head + storage. `/home` is a BeeGFS bind, so the user's home is created once and shared cluster-wide.
3. Bake the user into the compute image: `ansible-playbook site.yml --tags image`
   (runs `wwctl image syncuser --write` + image rebuild). Manual equivalent:
   `wwctl image syncuser --write rocky9 && wwctl image build rocky9`. (WW 4.7 = `image`, not `container`.)
4. Roll the new image to running compute nodes so they resolve the user (new nodes get it on first boot):
   from the workstation `IPMI_USER=diego IPMI_PASSWORD='<pass>' ACTION=cycle WAIT=1 ./bootstrap/power-compute.sh`.
5. **(Optional)** Slurm accounting — NOT required to submit jobs (`AccountingStorageEnforce` is unset, so any
   Unix user can run). Only for per-user accounting/enforcement:
   `sacctmgr -i add account fiehnlab` (once, if absent) then `sacctmgr -i add user <name> Account=fiehnlab`.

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

---

## Automation index (Plan A)

The following Ansible playbooks replace manual procedures. Run all from a workstation
or the head node (as noted) with the cluster repo and Ansible installed.

| Procedure | Playbook (Ansible-first) | Run from |
|-----------|--------------------------|----------|
| Provision/(re)boot compute (bulk or one) | `IPMI_USER=diego IPMI_PASSWORD=… [NODES="N …"] WAIT=1 ./bootstrap/power-compute.sh` | workstation |
| Add a compute node / revive node-7 (single, +register) | `ansible-playbook playbooks/add-compute.yml -e node=… -e confirm=yes` | workstation |
| Remove a compute node | `ansible-playbook playbooks/remove-compute.yml -e node=… -e confirm=yes` | head |
| Reprovision a node | `ansible-playbook playbooks/reprovision.yml -e node=… -e confirm=yes` | workstation |
| Add storage capacity | `ansible-playbook playbooks/add-storage.yml -e node=… -e confirm=yes` | workstation+head |
| Remove storage | `ansible-playbook playbooks/remove-storage.yml -e node=… -e confirm=yes` | head |
| Health check + auto-resume | `ansible-playbook playbooks/health-check.yml` | head (cron-safe) |
| Drift detection | `ansible-playbook playbooks/drift-check.yml` | head (cron-safe) |

**From-scratch cluster build:** see `docs/runbooks/tutorial/` for the step-by-step procedure.
