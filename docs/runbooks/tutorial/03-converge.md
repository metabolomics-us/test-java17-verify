# Step 03: Converge the Head Node

**Run from: head**

With the repo at `/root/cluster` on the head, run Ansible to configure the full control
plane: Warewulf, Slurm, BeeGFS management daemon, dnsmasq proxyDHCP, monitoring, and the
compute image build + node registration.

All commands in this step run on the **head node** as root.

> **Do not "fix" reachability with `-e ansible_host=…`.** If `192.168.5.31` is not routable from
> where you are sitting, run the converge **on** the head (`bootstrap/handoff.sh` puts the tree there
> for exactly this reason, and the head can SSH to itself over the fabric). An `ansible_host` override
> is a host variable for **every** host in the run, not just yours: `monitoring`'s `node` job builds one
> target per member of `groups['cluster']` from `hostvars[h].ansible_host`, so a single override made
> the head four targets and the storage tier none — ~11 h with no BeeGFS node metrics, invisible in the
> converge output. See issue #228; the role now asserts the render matches inventory.

## 1. Move to the Ansible directory

```bash
# Run from: head
cd /root/cluster/ansible
```

## 2. Run bootstrap-head.yml first

`bootstrap-head.yml` is a targeted pre-flight that ensures the head's own SSH keys,
vault access, and ansible.cfg are correct before the full site.yml run:

```bash
# Run from: head
ansible-playbook playbooks/bootstrap-head.yml
```

This playbook is idempotent and safe to re-run. It validates that the vault password file
exists at `~/.fiehnlab-vault-pass` and that Ansible can decrypt `group_vars/all/vault.yml`.
If the vault check fails, confirm your password file:

```bash
# Run from: head
ansible-vault view group_vars/all/vault.yml
```

## 3. Full converge with site.yml

> **From-scratch bare-metal build:** `site.yml` configures the storage nodes as part of its
> single run. Storage nodes must be **reachable with Rocky 9 installed** before you run it.
> If you have not yet installed the storage OS, **complete Step 04 section 0** first, then
> return here. Running site.yml against nodes that have no OS will fail the `[storage]` play.

Run the full site.yml to configure all stateful nodes (head + storage) in one pass:

```bash
# Run from: head
# From-scratch build — storage OS freshly installed (wipes stale BeeGFS data disk):
ansible-playbook site.yml -e storage_wipe=true

# Re-converge / add-a-node — storage data must be preserved (omit storage_wipe):
# ansible-playbook site.yml
```

> **DANGER — `storage_wipe=true` targets the whole `[storage]` group, which today includes
> `eclipse`.** The `storage` play runs against `hosts: storage` with no per-node exclusion, and
> `storage_wipe=true` unconditionally wipes every configured disk (member + spare) on **every**
> host in that group — including eclipse's live 23-disk bulk RAID6 arrays, not just kvm-node-10/11's
> NVMe. **Only pass `storage_wipe=true` for a genuine from-scratch build of kvm-node-10/11 with no
> other nodes (especially eclipse) present in `hosts.ini` yet.** If eclipse (or any other populated
> storage node) is already in `[storage]`, do not run this flag against the whole group — there is
> currently no built-in guard preventing it from wiping eclipse's data.

site.yml applies roles in this order, which is also the dependency order:

| Tag | Role(s) | What it configures |
|-----|---------|-------------------|
| `common` | common | /etc/hosts, NTP client baseline, SSH keys |
| `head` | head | Warewulf, slurmctld, slurmdbd, MariaDB, munge, dnsmasq proxyDHCP, network (nmstate), BeeGFS mgmtd |
| `image` | warewulf_image | Builds the Rocky 9 compute image (dnf chroot install) |
| `register` | node_register | Registers all `proposed_provisioning=yes` MACs from `inventory/macs.csv` into Warewulf |
| `storage` | storage | BeeGFS meta+storage daemons on every host in `[storage]` (serial: 1 — kvm-node-10 first). Today that's kvm-node-10/11 **plus `eclipse`** (bulk, unmirrored) — see the `storage_wipe` warning above. |
| `monitoring` | monitoring | Prometheus, Grafana, node/Slurm/BeeGFS exporters on the head |
| `beegfs_client` | head | Mounts `/mnt/beegfs` on the head and seeds `/home`, `/scratch`, `/opt/ohpc/pub` (runs after storage) |

### Per-phase tags (optional)

You can run each phase independently if you need to iterate on a single layer:

```bash
# Run from: head

# Head services only (Warewulf, Slurm, network, BeeGFS mgmtd)
ansible-playbook site.yml --tags head

# Build the compute image
ansible-playbook site.yml --tags image

# Register compute node MACs in Warewulf
ansible-playbook site.yml --tags register

# Monitoring stack
ansible-playbook site.yml --tags monitoring
```

Always run tags in the order shown in the table above — `head` must complete before
`image` (image build needs the Warewulf container store), and `register` needs `image`
complete (registers nodes against the built image).

## 4. Verify the head is healthy after converge

```bash
# Run from: head

# Warewulf is running and has the image
systemctl is-active warewulfd
wwctl image list

# Slurm control plane
systemctl is-active slurmctld slurmdbd
sinfo    # no compute nodes yet — that's expected

# proxyDHCP is up (NOT a full DHCP server — no address assignment)
systemctl is-active dnsmasq
ss -ulnp | grep ':67'    # dnsmasq on port 67, mode proxyDHCP only

# TFTP for iPXE
ls /var/lib/tftpboot/undionly.kpxe

# BeeGFS management daemon
systemctl is-active beegfs-mgmtd

# Monitoring
systemctl is-active prometheus grafana-server
```

## 5. Verify Warewulf registered the compute nodes

```bash
# Run from: head
wwctl node list -a | grep kvm-node
```

Expected: one row per compute node (1,3,4,5,6,7,8,9) with correct IPs and PXE MACs.
If a node is missing, check `inventory/macs.csv` has `proposed_provisioning=yes` for
that node and re-run `ansible-playbook site.yml --tags register`.

## End state

- Full head control plane running: Warewulf, slurmctld, slurmdbd, munge, dnsmasq, beegfs-mgmtd.
- Compute image built and stored in Warewulf.
- All 8 compute nodes registered by MAC (they will appear in `sinfo` once PXE-booted in step 05).
- Monitoring stack running (Grafana on `192.168.5.31:3000`, accessible via SSH tunnel — see `docs/runbooks/monitoring.md`).
- Storage nodes (kvm-node-10/11) running `beegfs-meta` + `beegfs-storage`, buddy-mirrored.
- `/mnt/beegfs` mounted on the head; `/home`, `/scratch`, `/opt/ohpc/pub` accessible.

Proceed to `04-provision-storage.md` to verify the BeeGFS tier, then `05-provision-compute.md`.
