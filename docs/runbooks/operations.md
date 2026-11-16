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
One command on the head (live to compute in ~60 s, no reboot, no image rebuild):
    bin/add-user.sh NAME UID PUBKEY [COMMENT]      # uid: unique, stable, >=1000
Then commit the list so it survives a rebuild: `git add ansible/group_vars/all/users.yml && git commit`.
Remove with `bin/del-user.sh NAME` (add `--purge` to also drop the head account + BeeGFS home).
Mechanism: the user is appended to `cluster_users`, created on the head (home on BeeGFS), and rendered
into the `users` Warewulf runtime overlay; `wwclient` applies it to running compute within ~60 s.
`sacctmgr` is optional (no association enforcement).

## Add storage capacity (no migration — spec §5.3)
1. Rack node, kickstart `provision/kickstart/storage-node.ks`, add to `[storage]` inventory + `beegfs_ids`.
2. `ansible-playbook site.yml --limit storage`
3. New targets join the pool; rebalance is optional (`beegfs-ctl --migrate` for old data).
   Buddy-mirror new targets in pairs: `beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage`.

## BeeGFS storage/meta daemon is down (clients hang)
Symptom: logins, `/mnt/beegfs` access, slurmd start and FlashEIC restarts hang on the compute nodes.
Check on the storage host: `systemctl status beegfs-storage beegfs-meta`; `beegfs-ctl --listtargets --nodetype=storage`.
Fix: `systemctl start beegfs-storage` (and `beegfs-meta`). Since the `storage` role installs a drop-in
(`/etc/systemd/system/beegfs-*.service.d/10-restart-always.conf`: `Restart=always`, `RestartSec=10s`,
`StartLimitIntervalSec=0`) the daemons restart themselves after any exit, including a clean one.
Incident 2026-11-14 23:27: a NetworkManager event on kvm-node-10 made beegfs-storage exit with status 0;
the stock unit has `Restart=no`, so it stayed down ~44 h. `Restart=on-failure` would NOT have helped (exit 0),
hence `always`. An admin `systemctl stop` still keeps the daemon stopped.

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

The ansible-vault password (`~/.fiehnlab-vault-pass` on the control host) is
deliberately NOT in that set: losing it costs about twenty minutes, not the
cluster, because every secret it holds is also deployed on the head and can
be read back — see [vault-recovery.md](vault-recovery.md). Losing it was a
real event on 2026-09-22, and the repository could not be converged at all
until the vault was rebuilt.

## Security posture (accepted; revisit if subnet trust changes)
The compute image embeds `munge.key` + BeeGFS `connauthfile` and is served over
unauthenticated HTTP by Warewulf; known-MACs-only DHCP does not defeat MAC spoofing
on 192.168.5.0/24. Accepted on the lab-controlled subnet. Hardening path:
`secure: true` (Warewulf asset keys) in `warewulf.conf` + secrets via per-node overlays.

The **compute BMC credentials** are in the same class: Warewulf renders `Ipmi.Password` into
the wwinit overlay, so while `secure: false` any host on the fabric that can fetch an overlay
(including the web-exposed kvm-node-7/8) can read them. That is why the compute BMCs use a
separate `vault_bmc_compute_password`; the head/storage admin password
(`vault_bmc_admin_password`) is set in-band and never leaves the head. See
[bmc-access.md](bmc-access.md).

---

## Automation index (Plan A)

The following Ansible playbooks replace manual procedures. Run all from a workstation
or the head node (as noted) with the cluster repo and Ansible installed.

| Procedure | Playbook (Ansible-first) | Run from |
|-----------|--------------------------|----------|
| Provision/(re)boot compute (bulk or one) | `IPMI_USER=<bmc-user> IPMI_PASSWORD=… [NODES="N …"] WAIT=1 ./bootstrap/power-compute.sh` | workstation |
| Add a compute node / revive node-7 (single, +register) | `ansible-playbook playbooks/add-compute.yml -e node=… -e confirm=yes` | workstation |
| Remove a compute node | `ansible-playbook playbooks/remove-compute.yml -e node=… -e confirm=yes` | head |
| Reprovision a node | `ansible-playbook playbooks/reprovision.yml -e node=… -e confirm=yes` | workstation |
| Add storage capacity | `ansible-playbook playbooks/add-storage.yml -e node=… -e confirm=yes` | workstation+head |
| Remove storage | `ansible-playbook playbooks/remove-storage.yml -e node=… -e confirm=yes` | head |
| Health check + auto-resume | `ansible-playbook playbooks/health-check.yml` | head (cron-safe) |
| Drift detection | `ansible-playbook playbooks/drift-check.yml` | head (cron-safe) |

**From-scratch cluster build:** see `docs/runbooks/tutorial/` for the step-by-step procedure.
