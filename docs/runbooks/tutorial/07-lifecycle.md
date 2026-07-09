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
> script is simpler: `IPMI_USER=<bmc-user> IPMI_PASSWORD='<pass>' NODES="NN" WAIT=1 ./bootstrap/power-compute.sh`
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
from the **workstation** (which has VLAN 40 access to the `192.168.40.0/24` BMC subnet).

```bash
# Run from: workstation

# Check power state of all compute nodes
IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh status

# Check a subset of nodes
IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh status 1 3 9

# Warm-reset one node (e.g. after a kernel hang)
IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh reset 7

# Power off nodes before hardware work
IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh off 6 7

# Power on all compute nodes
IPMI_USER=<bmc-user> ./scripts/ipmi-power.sh on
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

### Special case: an unmirrored bulk-capacity node (worked example — `eclipse`)

Not every storage node has a buddy partner. `eclipse` was added as a lone bulk-capacity node
(23 JBOD SAS HDDs behind a hardware RAID controller) with no matching node to mirror against —
its redundancy comes entirely from local **mdadm RAID6**, not BeeGFS buddy mirroring. This is a
real, currently-deployed node; its full `host_vars` is at `ansible/host_vars/eclipse.yml` and is
worth reading end to end before repeating the pattern.

The defaults in `ansible/group_vars/storage.yml` assume kvm-node-10/11's layout: a single NVMe
target per node, buddy-mirrored, also running `beegfs-meta`. Override these per-host for a
different topology:

- **`beegfs_disk_layout: mdadm_raid6`** (default: `nvme_single`) — selects the JBOD + mdadm
  role path (`ansible/roles/storage/tasks/disk-mdadm-raid6.yml`) instead of the single-NVMe path.
- **`beegfs_run_meta: false`** (default: `true`) — bulk HDD capacity nodes should not host
  metadata; keep small, latency-sensitive metadata I/O on the existing fast NVMe pair.
- **`beegfs_mdadm_arrays`** — one BeeGFS storage target per array. Each array lists `members`
  and `spares` as **WWN-based `/dev/disk/by-id/wwn-...` paths, never `/dev/sdX`** — device-letter
  enumeration is not stable across reboots on JBOD controllers, and using it would risk building
  the array from the wrong disks after a reboot. `level`, `mount`, and `fs` are per-array too, so
  an asymmetric split (eclipse uses 11+1 and 10+1 across 23 real disks, since 23 doesn't divide
  evenly into two 12s) is expressed directly.
- **`beegfs_storage_targets`** — one `{path, suffix}` entry per array/mount, matching
  `beegfs_mdadm_arrays` one-to-one.
- **`storage_wipe=true`** (extra var, off by default) — pass this on the **first** converge only
  if any array member previously carried a filesystem/partition table (leftover from a prior
  install attempt or vendor burn-in). It zeroes every configured member and spare first via
  `wipefs`/`sgdisk --zap-all`. **DESTRUCTIVE** — omit it on every converge after the array exists.
- **`storage_boot_disk_size_gb`** — some JBOD controllers present the OS boot volume as just
  another generic `/dev/sdX` through the same enumeration as the bulk disks, and that
  enumeration is **not stable across boots**. If a hardcoded boot-disk letter (the
  `storage_boot_disk` default path in `provision/kickstart/storage-node.ks.j2`) would risk
  landing the install on the wrong device, set this instead: the kickstart's `%pre` script
  identifies the boot disk **by size** (with a retry loop for slow controller POST
  enumeration). Match the kickstart's own decimal-GB math, not a controller UI's GiB label —
  eclipse's controller displayed "476.437 GB" for what the kickstart correctly computes as
  ~511 decimal GB (476.437 GiB × 1024³ ÷ 10⁹).
- **`acpi_mask_gpe: <int>`** — some boards' BIOS ACPI tables define a GPE whose handler
  references an ACPI object missing from that board's own DSDT, so the GPE storms (fires
  forever, roughly once a second, flooding dmesg and burning CPU) instead of firing once and
  clearing. Set this to the GPE's sysfs index (`/sys/firmware/acpi/interrupts/gpeNN`) to mask it.
  **The `acpi_mask_gpe=` kernel boot argument alone is not sufficient** — on eclipse's
  kernel/board, ACPICA correctly masks the GPE during early boot, but something re-enables it
  again well before userspace starts, and the storm resumes on every reboot. The `common` role's
  task (`ansible/roles/common/tasks/main.yml`) sets the kernel argument as best-effort defense in
  depth, but relies on a systemd oneshot unit (positioned as early in boot ordering as systemd
  allows) to reapply the mask every boot — this is the mechanism that actually holds, confirmed
  by two real reboot tests on eclipse.

**Unmirrored nodes need one more flag on the playbook run** — pass `mirror_pair=no` (default
`yes`) to skip automatic buddy-group pairing. Instead of pairing, the playbook creates (or
extends) a separate BeeGFS **storage pool** named `bulk` holding the node's unmirrored targets,
and mounts it at `/mnt/beegfs/bulk`:

```bash
# Run from: head
ansible-playbook playbooks/add-storage.yml -e node=eclipse -e confirm=yes -e mirror_pair=no
```

Verify the bulk pool and that writes to it land only on the new node's own targets:

```bash
# Run from: head
beegfs-ctl --liststoragepools                       # expect a "bulk" pool with the new target IDs
beegfs-ctl --getentryinfo /mnt/beegfs/bulk           # confirm it's pinned to the bulk pool, not default
echo test | tee /mnt/beegfs/bulk/write-test.txt
beegfs-ctl --getentryinfo /mnt/beegfs/bulk/write-test.txt   # target IDs must be this node's own
```

---

## Remove a storage node

Removing a storage node breaks the buddy pair unless the data has been migrated. The
playbook refuses to proceed if removal would leave a target without a buddy partner,
unless you explicitly accept the data loss risk:

> **Unmirrored bulk nodes (e.g. `eclipse`) have no buddy partner to begin with** — their
> redundancy is local mdadm RAID6, not another node. There is nowhere to migrate their targets
> *to* except the node's own other array, which protects against a disk failure but not a node
> failure. Removing one of these nodes means fully evacuating its `bulk`-pool data to a
> mirrored/buddy target elsewhere first, not `--migrateTo` within the same node.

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
