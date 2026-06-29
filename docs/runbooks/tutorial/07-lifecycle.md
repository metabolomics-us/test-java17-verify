# Step 07: Lifecycle Operations

This step is a reference for the most common day-2 changes: adding and removing compute
and storage nodes. All operations use the playbooks in `ansible/playbooks/`. For a
complete reference see `docs/runbooks/operations.md`.

---

## Add a compute node

Use this procedure when adding a brand-new compute node or re-adding one that was removed.

### Prerequisites

1. **Record the MAC.** Get the node's PXE NIC MAC (10G NIC for G7 nodes, `ens2f0`; I350
   for kvm-node-9, `enp7s0f0`). You can read it from the BIOS or capture it by watching
   `journalctl -u dnsmasq -f` on the head while the node PXE-attempts.

2. **Add the MAC to inventory/macs.csv.** Add a row with `proposed_provisioning=yes`:

   ```
   kvm-node-NN,ens2f0,<pxe-mac>,,,up,10000Mb,,yes,new node
   ```

   Commit the change to the repo on the head:

   ```bash
   # Run from: head
   cd /root/cluster
   git add inventory/macs.csv
   git commit -m "inventory: add kvm-node-NN MAC"
   ```

3. **Add the node to slurm.conf.j2.** Edit
   `ansible/roles/head/templates/slurm.conf.j2` and add the node to the appropriate
   `NodeName=` line and partition(s). Then apply the head role so slurmctld picks it up:

   ```bash
   # Run from: head
   cd /root/cluster/ansible
   ansible-playbook site.yml --tags head
   scontrol reconfigure
   ```

4. **Set BIOS PXE-first.** For G7 nodes: enter RBSU (F9) and move the 10G NIC to
   boot position 1. For other nodes, consult the BIOS menu.

### Run the playbook

```bash
# Run from: workstation
IPMI_USER=<user> IPMI_PASSWORD='<pass>' \
  ansible-playbook ansible/playbooks/add-compute.yml \
  -e node=kvm-node-NN -e confirm=yes
```

The playbook registers the node in Warewulf, sets a one-time PXE boot via IPMI, powers
the node on, and polls until `sinfo` shows it `idle`.

> If the node is **already registered** (just needs a (re)boot into the image), the workstation
> script is simpler: `IPMI_USER=diego IPMI_PASSWORD='<pass>' NODES="NN" WAIT=1 ./bootstrap/power-compute.sh`
> — it also provisions all compute at once (default `NODES`), with `ACTION=on|off|status|cycle`.

---

## Remove a compute node

Use this when decommissioning a node or taking it out of service for hardware work.

```bash
# Run from: head
cd /root/cluster/ansible
ansible-playbook playbooks/remove-compute.yml -e node=kvm-node-NN -e confirm=yes
```

The playbook drains the node in Slurm (waits for running jobs to finish), removes it
from Warewulf, and powers it off via IPMI. After the playbook completes:

1. Remove or comment out the `NodeName=` entry from `ansible/roles/head/templates/slurm.conf.j2`.
2. Re-run `ansible-playbook site.yml --tags head` and `scontrol reconfigure`.
3. Optionally remove the MAC row from `inventory/macs.csv` and commit.

---

## Power control (day-2)

For day-2 on/off/reset/status operations on compute nodes, use `scripts/ipmi-power.sh`
from the **workstation** (which has br40 access to the `192.168.40.0/24` BMC subnet).

```bash
# Run from: workstation

# Check power state of all compute nodes
IPMI_USER=diego ./scripts/ipmi-power.sh status

# Check a subset of nodes
IPMI_USER=diego ./scripts/ipmi-power.sh status 1 3 9

# Warm-reset one node (e.g. after a kernel hang)
IPMI_USER=diego ./scripts/ipmi-power.sh reset 7

# Power off nodes before hardware work
IPMI_USER=diego ./scripts/ipmi-power.sh off 6 7

# Power on all compute nodes
IPMI_USER=diego ./scripts/ipmi-power.sh on
```

Commands: `on | off | reset | cycle | status`. Nodes can be bare numbers (`1`) or
`kvm-node-N` — the default (no node list) targets all compute nodes (`1 3 4 5 6 7 8 9`).
If `IPMI_PASSWORD` is not set the script prompts for it; it is never stored or logged.

> **`ipmi-power.sh` vs `power-compute.sh`:** `bootstrap/power-compute.sh` is
> provisioning-specific — it sets a one-time PXE boot via IPMI, powers the node on, then
> optionally polls `sinfo` until the node appears `idle`. Use it when you need a node to
> re-image from the Warewulf golden image (e.g. initial build, reprovision). Use
> `scripts/ipmi-power.sh` for everything else: checking power state, rebooting a stuck node,
> powering nodes off for hardware work, etc.

---

## Add a storage node

Use this to expand the storage tier with a third (or fourth) node. Storage nodes must
be installed first (Rocky 9 via kickstart in `provision/kickstart/storage-node.ks`)
and reachable by SSH from the head before running the playbook.

### Prerequisites

1. **Add the node to hosts.ini.** Edit `ansible/inventory/hosts.ini` and add the new
   node under `[storage]`:

   ```ini
   [storage]
   kvm-node-10 ansible_host=192.168.5.29 storage_10g_mac=0c:c4:7a:78:a4:b7
   kvm-node-11 ansible_host=192.168.5.30 storage_10g_mac=0c:c4:7a:7c:35:5d
   kvm-node-NN ansible_host=192.168.5.XX storage_10g_mac=<mac>
   ```

2. **Assign BeeGFS target IDs.** New meta and storage targets need unique IDs. The
   existing targets use IDs 1/2 (meta) and 101/201 (storage). Add the new IDs to
   `ansible/group_vars/storage.yml` under `beegfs_ids`.

### Run the playbook

```bash
# Run from: head
cd /root/cluster/ansible
ansible-playbook playbooks/add-storage.yml -e node=kvm-node-NN -e confirm=yes
```

After the playbook completes, buddy-mirror the new targets in pairs:

```bash
# Run from: head
beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage
beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=meta
```

Verify the new targets appear:

```bash
# Run from: head
beegfs-ctl --listtargets --nodetype=storage --state
beegfs-ctl --listmirrorgroups --nodetype=storage
```

---

## Remove a storage node

Removing a storage node breaks the buddy pair unless the data has been migrated. The
playbook refuses to proceed if removal would leave a target without a buddy partner,
unless you explicitly accept the data loss risk:

```bash
# Run from: head
cd /root/cluster/ansible

# Safe remove (playbook fails if it would break redundancy):
ansible-playbook playbooks/remove-storage.yml -e node=kvm-node-NN -e confirm=yes

# Force remove (accepts loss of redundancy — only for decommission after full evacuation):
ansible-playbook playbooks/remove-storage.yml \
  -e node=kvm-node-NN -e confirm=yes -e force_lose_redundancy=yes
```

Before removing a storage node, migrate its data:

```bash
# Run from: head
beegfs-ctl --migrate --nodetype=storage --targetid=<target-id> \
  --migrateFrom=<target-id> --migrateTo=<other-target-id>
```

After the migration completes and the playbook succeeds, remove the node from
`ansible/inventory/hosts.ini` and commit.

---

## Add / remove a user

One command on the head (live to compute in ~60 s, no reboot):
```bash
bin/add-user.sh NAME UID PUBKEY [COMMENT]      # uid: unique, stable, >=1000
git add ansible/group_vars/all/users.yml && git commit
```

Remove with:
```bash
bin/del-user.sh NAME                           # remove from live cluster + repo
bin/del-user.sh NAME --purge                   # also drop head account + BeeGFS home
```

See `docs/runbooks/operations.md` for details.

---

## Patch the compute image

The one-image model means patching all compute nodes means editing one chroot:

```bash
# Run from: head

# Install or update a package in the compute image
wwctl image exec rocky9 -- dnf -y install <package>
# Warewulf auto-rebuilds the image after exec

# Rolling reboot (nodes come back idle after each reboot)
scontrol reboot nextstate=resume kvm-node-[1,3-9]
```

See `docs/runbooks/operations.md` for the full maintenance model and additional day-2 procedures.
