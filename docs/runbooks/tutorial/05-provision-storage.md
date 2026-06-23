# Step 05: Provision Storage Nodes

**Run from: head**

This step brings up the BeeGFS storage tier: kvm-node-10 and kvm-node-11, buddy-mirrored
for HA. Both nodes are already installed (Rocky 9.8, kickstart-provisioned as of the
initial build), already in `ansible/inventory/hosts.ini` under `[storage]`, and reachable
from the head.

## Storage node facts

| Node | Fabric IP | 10G NIC | 10G MAC | Role |
|------|-----------|---------|---------|------|
| kvm-node-10 | 192.168.5.29 | eno4 | 0c:c4:7a:78:a4:b7 | BeeGFS meta #1 + storage #101 |
| kvm-node-11 | 192.168.5.30 | eno4 | 0c:c4:7a:7c:35:5d | BeeGFS meta #2 + storage #201 |

The storage role configures: `beegfs-meta`, `beegfs-storage`, BeeGFS connauth secret,
NTP client (chrony → head), nmstate network config, and the buddy mirror group.

## 1. Confirm storage nodes are reachable

```bash
# Run from: head
ansible storage -m ping
```

Both nodes must return `SUCCESS`. If either fails, check SSH access:

```bash
# Run from: head
ssh root@192.168.5.29 hostname
ssh root@192.168.5.30 hostname
```

## 2. Run the storage tag

```bash
# Run from: head
cd /root/cluster/ansible
ansible-playbook site.yml --tags storage
```

`site.yml` applies the storage role with `serial: 1` — it configures kvm-node-10 first,
then kvm-node-11. This is intentional: if the first node fails the second is untouched,
preserving the existing buddy pair.

The storage role:
1. Installs BeeGFS packages (`beegfs-meta`, `beegfs-storage`, `beegfs-helperd`, `beegfs-utils`).
2. Writes the BeeGFS connauth file (from vault) to `/etc/beegfs/connauthfile`.
3. Configures `beegfs-meta.conf` and `beegfs-storage.conf` with the head's mgmtd IP (`192.168.5.31`).
4. Starts and enables `beegfs-meta` and `beegfs-storage`.
5. Sets `beegfs_target_offline_timeout_secs: 200` on all daemons (uniform value for HA consistency).
6. Registers meta and storage targets with the management daemon on the head.

## 3. Verify targets are registered

From the head (which runs `beegfs-mgmtd`):

```bash
# Run from: head

# Meta nodes
beegfs-ctl --listnodes --nodetype=meta
# Expected: 2 nodes (IDs 1 and 2, one per storage host)

# Storage nodes
beegfs-ctl --listnodes --nodetype=storage
# Expected: 2 nodes (IDs 101 and 201)

# Storage target states — must show Online/Good
beegfs-ctl --listtargets --nodetype=storage --state
```

## 4. Verify the buddy mirror group

The Ansible storage role creates the buddy mirror group automatically on first run.
Confirm it exists:

```bash
# Run from: head

# Storage buddy mirror group
beegfs-ctl --listmirrorgroups --nodetype=storage
# Expected: one group with primary target 101 (node-10) mirroring to 201 (node-11)

# Meta buddy mirror group
beegfs-ctl --listmirrorgroups --nodetype=meta
# Expected: one group with primary meta 1 mirroring to meta 2
```

If the mirror groups are missing (first-time build), create them:

```bash
# Run from: head
beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=storage
beegfs-ctl --addmirrorbuddygroup --automatic --nodetype=meta
```

Then enable mirroring on the filesystem root:

```bash
# Run from: head
beegfs-ctl --setpattern --pattern=buddymirror --chunksize=512k --numtargets=1 /mnt/beegfs
```

## 5. Verify the BeeGFS filesystem is mounted

The head and compute nodes mount BeeGFS at `/mnt/beegfs` with bind mounts for
`/home`, `/scratch`, and `/opt/ohpc/pub`. On the head:

```bash
# Run from: head
beegfs-ctl --getentryinfo /mnt/beegfs
mount | grep beegfs
ls /home /scratch /opt/ohpc/pub
```

On a compute node (once step 04 is complete):

```bash
# Run from: head
srun -N1 mount | grep beegfs
srun -N1 ls /scratch
```

## Adding a new storage node in the future

If you are adding a third or fourth storage node (beyond kvm-node-10/11), use
`playbooks/add-storage.yml` instead of site.yml:

```bash
# Run from: head
# First: add the new node to ansible/inventory/hosts.ini under [storage]
# Then:
ansible-playbook playbooks/add-storage.yml -e node=kvm-node-NN -e confirm=yes
```

See `07-lifecycle.md` for the full new-storage-node procedure.

## End state

- kvm-node-10 and kvm-node-11 running `beegfs-meta` and `beegfs-storage`.
- One buddy mirror group for meta and one for storage — no single point of failure.
- `/mnt/beegfs` mounted on the head; `/home`, `/scratch`, `/opt/ohpc/pub` accessible.
- Target states `Online/Good` in `beegfs-ctl --listtargets --state`.

Proceed to `06-validate.md` to run the full validation suite.
