# Step 04: Provision Storage Nodes

> **Storage is provisioned before compute** so the BeeGFS tier is ready when compute nodes boot
> and mount it as clients (step 05).

**Run from: head**

This step brings up the BeeGFS storage tier: kvm-node-10 and kvm-node-11, buddy-mirrored
for HA. Both nodes are in `ansible/inventory/hosts.ini` under `[storage]`.

**Two entry points:**
- **From-scratch build (bare metal):** the storage nodes have no OS yet. Run **section 0
  (PXE-install the storage OS)** first, then continue from section 1.
- **Add-a-node / nodes already installed:** the nodes already run Rocky 9 and are reachable
  from the head. **Skip section 0** and start at section 1.

## Storage node facts

| Node | Fabric IP | 10G NIC | 10G MAC | Role |
|------|-----------|---------|---------|------|
| kvm-node-10 | 192.168.5.29 | eno4 | 0c:c4:7a:78:a4:b7 | BeeGFS meta #1 + storage #101 |
| kvm-node-11 | 192.168.5.30 | eno4 | 0c:c4:7a:7c:35:5d | BeeGFS meta #2 + storage #201 |
| eclipse | 192.168.5.160 | enp3s0f1 | ac:1f:6b:40:4c:7b | BeeGFS storage-only #301/#302, JBOD + mdadm RAID6, unmirrored (day-2 addition — not part of this step's from-scratch build; see `07-lifecycle.md`) |

The storage role configures: `beegfs-meta`, `beegfs-storage`, BeeGFS connauth secret,
NTP client (chrony → head), nmstate network config, and the buddy mirror group.

## 0. PXE-install the storage OS (from-scratch builds only)

**Run from: head (arm) + workstation (PXE/power). Skip this whole section for add-a-node builds.**

For a bare-metal build the storage nodes have no OS. Install Rocky 9 on them via the same
PXE+kickstart path used for the initial build. The kickstart (`provision/kickstart/storage-node.ks.j2`)
carries a `%pre` MAC guard keyed on each node's `storage_10g_mac`, so it refuses to partition the
wrong chassis; `ignoredisk --only-use=sda` confines all wipes to the OS disk (the BeeGFS NVMe is
untouched at install time).

1. **Arm the install (head).** In `ansible/inventory/hosts.ini`, add `pxe_install=true` to the
   `kvm-node-10` and `kvm-node-11` rows. This is a temporary arming flag — you remove it in step 6.

2. **Render the MAC-named kickstarts (head).** The renderer names each file by the node's 10G MAC
   so iPXE's `${mac:hexhyp}` resolves it:

   ```bash
   # Run from: head
   cd /root/cluster/ansible
   ansible-playbook playbooks/render-kickstarts.yml
   ls /srv/provision/ks/0c-c4-7a-78-a4-b7.ks /srv/provision/ks/0c-c4-7a-7c-35-5d.ks   # node-10 / node-11
   ```

3. **Re-render dnsmasq with the install tags armed (head).** This adds the `ksinstall` MAC tags so a
   booting storage node is offered the Rocky netboot installer instead of the compute image:

   ```bash
   # Run from: head
   ansible-playbook site.yml --tags common,head
   systemctl is-active install-assets-http dnsmasq
   curl -sI http://192.168.5.31:8000/ks/0c-c4-7a-78-a4-b7.ks    # expect HTTP/1.0 200
   ```

4. **Install each storage node (workstation) — loop-safe, identical for every node.**
   `install-storage.sh` does, per node: one-time PXE boot (cycling the node if it's on, powering it
   on if off) → the kickstart installs and then
   **powers the node off** (the ks ends in `poweroff`) → it polls IPMI until the node is off → sets
   the BMC **disk-first (persistent)** → powers it back on. Because the node is *off* between install
   and the controlled power-on, a PXE-first BIOS can never reboot back into the installer (the loop
   that would otherwise hit only some nodes). The `%pre` MAC guard still protects the wrong chassis.

   > **No BIOS change needed.** Storage nodes may be left **PXE-first** in BIOS — the persistent IPMI
   > disk override set here boots them from disk on every boot. (And in steady state `ksinstall` is
   > disarmed, so a stray PXE attempt gets nothing from the head and falls through to disk — no loop.)
   > **Compute nodes stay PXE-first by design** — they're stateless and PXE-boot the Warewulf image
   > every time, so don't set the whole fleet disk-first.

   ```bash
   # Run from: workstation — both storage nodes (or NODES="11" for one)
   IPMI_USER=<user> IPMI_PASSWORD='<pass>' ./bootstrap/install-storage.sh
   # watch an install over SOL in another terminal:
   #   ipmitool -I lanplus -H 192.168.40.29 -U <user> -E sol activate
   ```

5. **Wait for both to come up reachable (head).**

   ```bash
   # Run from: head
   ansible storage -m ping    # both must return SUCCESS
   ```

6. **Disarm (head).** Remove `pxe_install=true` from both rows in `hosts.ini`, then re-render dnsmasq
   so the install tags are no longer served (the BMCs are already disk-first from step 4):

   ```bash
   # Run from: head
   sed -i -E 's/ pxe_install=true//' inventory/hosts.ini
   ansible-playbook site.yml --tags head
   ```

Both nodes now run Rocky 9 and are reachable from the head. Continue to section 1.

## 1. Confirm storage nodes are reachable

```bash
# Run from: head
ansible storage -m ping
```

Every host in `[storage]` must return `SUCCESS` — that's kvm-node-10/11 for a from-scratch build,
plus any nodes added since (e.g. `eclipse`, 192.168.5.160, on the live cluster today). If any fail,
check SSH access:

```bash
# Run from: head
ssh root@192.168.5.29 hostname   # kvm-node-10
ssh root@192.168.5.30 hostname   # kvm-node-11
ssh root@192.168.5.160 hostname  # eclipse (if present in hosts.ini)
```

## 2. Run the storage tag

> **From-scratch single-run:** if you completed section 0 above and then ran `site.yml` in Step 03
> with `-e storage_wipe=true`, the storage role has already run as part of that single pass.
> **Skip this section** and proceed to section 3 to verify targets are registered.

For **add-a-node or standalone re-converge** (storage nodes already have an OS, site.yml has not
run yet for storage):

```bash
# Run from: head
cd /root/cluster/ansible
ansible-playbook site.yml --tags common,storage                       # add-a-node / re-converge (preserves data)
# ansible-playbook site.yml --tags common,storage -e storage_wipe=true  # from-scratch rebuild ONLY (see note)
```

> **Include `common`:** the `common` role (runs on `hosts: cluster` = head + storage) installs
> `node_exporter` on every storage host — a `--tags storage`-only run skips it, leaving node-10/11
> (and eclipse, if present) invisible to Prometheus/Grafana. `common` on the head is an idempotent no-op.

> **From-scratch rebuild:** pass `-e storage_wipe=true`. A bare-metal rebuild reinstalls the OS but
> leaves the BeeGFS data disk (`nvme0n1`) intact, so a stale `format.conf` from the previous cluster
> makes `beegfs-setup-{meta,storage}` skip and the daemons fail (`No metadata storage directory
> specified`). The flag zeroes `nvme0n1` (DESTRUCTIVE — disposable data only). **Omit it** for an
> add-a-node or re-converge where the data must survive; the default path never touches the disk.
>
> **DANGER:** `storage_wipe=true` applies to the *entire* `[storage]` group with no per-node
> exclusion — if `eclipse` (or any other already-populated storage node) is in `hosts.ini`, this
> flag wipes its disks too. Only use it for a genuine from-scratch kvm-node-10/11 build, before
> any other node has been added to `[storage]`.

`site.yml` applies the per-host storage setup with `serial: 1` — it configures kvm-node-10 first,
then kvm-node-11. This is intentional: if the first node fails the second is untouched,
preserving the existing buddy pair. Buddy-mirror group creation then runs in a separate,
**non-serial** finalize play (after both nodes are up), so automatic pairing sees both targets.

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
# Expected: 2 nodes (IDs 1 and 2) for a from-scratch kvm-node-10/11 build. Stays 2 even with
# eclipse present — bulk nodes run beegfs_run_meta: false and never register as meta.

# Storage nodes
beegfs-ctl --listnodes --nodetype=storage
# Expected: 2 nodes (IDs 101 and 201) for a from-scratch kvm-node-10/11 build. On the live
# cluster today, eclipse contributes two more (301, 302) — see beegfs_ids in
# ansible/group_vars/storage.yml.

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

## 4.5 BeeGFS client on the head

> **Single-run (from-scratch or full site.yml):** `site.yml` ends with a dedicated `beegfs_client`
> play that runs on the head with `beegfs_storage_ready=true` **after** the storage play completes.
> `/mnt/beegfs` is already mounted and the shared trees are seeded. **Skip this section.**

For a **standalone storage-only re-converge** (`--tags common,storage` without the full site.yml),
the `beegfs_client` play did not run. Mount BeeGFS on the head manually:

```bash
# Run from: head
cd /root/cluster/ansible
ansible-playbook site.yml --tags beegfs_client
```

Compute nodes pick up the mount on their next boot (the image already carries the client config).

## 5. Verify the BeeGFS filesystem is mounted

The head and compute nodes mount BeeGFS at `/mnt/beegfs` with bind mounts for
`/home`, `/scratch`, and `/opt/ohpc/pub`. On the head:

```bash
# Run from: head
beegfs-ctl --getentryinfo /mnt/beegfs
mount | grep beegfs
ls /home /scratch /opt/ohpc/pub
```

Later, once compute nodes are provisioned (step 05), verify the client mount from one:

```bash
# Run from: head
srun -N1 mount | grep beegfs
srun -N1 ls /scratch
```

## Adding a new storage node in the future

If you are adding a third or fourth storage node (beyond kvm-node-10/11), use
`playbooks/add-storage.yml` instead of site.yml. `eclipse`, the cluster's bulk-capacity
storage node, was added exactly this way — see the worked example in `07-lifecycle.md`
for its unmirrored (`-e mirror_pair=no`) variant of this procedure.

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
- If `eclipse` is present in `hosts.ini` (it is on the live cluster today): running
  `beegfs-storage` only (no meta), contributing unmirrored bulk targets 301/302 — see
  `07-lifecycle.md` for its worked example and why it has no buddy group.

Proceed to `05-provision-compute.md` to PXE-boot the compute nodes — the storage tier is now up,
so each node mounts BeeGFS on boot.
