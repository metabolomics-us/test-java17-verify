# Step 05: Provision Compute Nodes

**Run from: workstation** (IPMI power control) and **head** (status verification)

This step PXE-boots all eight compute nodes into the Warewulf golden image. Each node
is brought in one at a time via `playbooks/add-compute.yml`, which registers the node
in Warewulf, sets a one-time PXE boot via IPMI, powers the node on, and waits for it
to appear idle in Slurm.

## Prerequisites

- Steps 03–04 complete: head converged, compute image built + MACs registered, **and the storage
  tier (step 04) is up** — so each node mounts BeeGFS on boot rather than coming up without `/scratch`.
- `inventory/macs.csv` has a `proposed_provisioning=yes` row for each node.
- IPMI credentials in environment (not stored): `IPMI_USER` and `IPMI_PASSWORD`.
- For G7 nodes (1,3,4,5,6,7,8): BIOS set to PXE-first on the 10G NIC (`ens2f0`).
  G7 BIOS path: POST → **F9 (RBSU)** → Standard Boot Order → move "Embedded FlexibleLOM 1 Port 1" or
  the 10G NIC entry to position 1, disk to position 2. Save and exit.

## BIOS PXE order for HP G7 nodes

For each G7 node (kvm-node-1,3,4,5,6,7,8), set PXE-first via RBSU before running the playbook:

1. IPMI power on: `ipmitool -I lanplus -H 192.168.40.<19+N> -U <user> -E chassis power on`
2. Immediately open SOL: `ipmitool -I lanplus -H 192.168.40.<19+N> -U <user> -E sol activate`
3. When the HP logo appears press **F9** to enter RBSU.
4. Navigate to **Standard Boot Order (IPL)** and move the 10G NIC to position 1.
5. Save and power off. The `add-compute.yml` playbook will power it on correctly.

For kvm-node-9 (Supermicro fat node): BIOS → Boot → set PXE on `enp7s0f0` (I350 first port) first.

## Add each compute node

Run `add-compute.yml` for each node. Pass IPMI credentials in the environment; they are
never stored:

```bash
# Run from: workstation
# Repeat for each node: N = 1, 3, 4, 5, 6, 7, 8, 9

IPMI_USER=<user> IPMI_PASSWORD='<pass>' \
  ansible-playbook ansible/playbooks/add-compute.yml \
  -e node=kvm-node-1 -e confirm=yes
```

The playbook:
1. Asserts the node's PXE MAC is present in `inventory/macs.csv` with `proposed_provisioning=yes`.
2. Runs `ansible-playbook site.yml --tags register` on the head to ensure the node is in Warewulf.
3. Sets a one-time PXE boot via IPMI: `ipmitool ... chassis bootdev pxe`.
4. Powers the node on.
5. Polls `sinfo` until the node appears `idle` (up to 15 minutes, checking every 15 seconds).

Run all eight nodes (you can overlap them — each takes ~5 minutes to boot and register):

```bash
# Run from: workstation
for N in 1 3 4 5 6 7 8 9; do
  IPMI_USER=<user> IPMI_PASSWORD='<pass>' \
    ansible-playbook ansible/playbooks/add-compute.yml \
    -e node=kvm-node-${N} -e confirm=yes
done
```

## node-7 revival

kvm-node-7 rejoins the cluster for the first time after being offline. Its PXE MAC
(fabric NIC `ens2f0`, assigned IP `192.168.5.26`) is already recorded in `inventory/macs.csv`
as of PR #33 — no additional MAC registration is needed.

For node-7 specifically:
1. Confirm `macs.csv` has a row with `node=kvm-node-7`, `proposed_provisioning=yes`, and the PXE MAC filled in.
2. Check its BIOS boot order (G7 RBSU, same procedure as above): 10G NIC (`ens2f0`) must be first.
3. The node's IPMI BMC is at `192.168.40.26` (formula: 19 + 7 = 26).
4. Run the playbook:

```bash
# Run from: workstation
IPMI_USER=<user> IPMI_PASSWORD='<pass>' \
  ansible-playbook ansible/playbooks/add-compute.yml \
  -e node=kvm-node-7 -e confirm=yes
```

The playbook will PXE-boot node-7 into the golden image. Because it is stateless
(Warewulf tmpfs root), there is no OS migration — it boots fresh like every other
compute node. The local NVMe is initialized by the ignition overlay to 16 GiB swap
plus `/scratch/local`.

## Verify all compute nodes are idle

Once all eight nodes have been added, confirm from the head:

```bash
# Run from: head
sinfo
```

Expected output: all eight compute nodes showing `idle` in the `compute` partition.
Example:

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
compute*     up   infinite      8   idle kvm-node-[1,3-9]
mpi          up   infinite      7   idle kvm-node-[1,3-8]
bigmem       up   infinite      1   idle kvm-node-9
```

If a node shows `down` or `drain` rather than `idle`, check:

```bash
# Run from: head
sinfo -N -l    # shows reason field
journalctl -u dnsmasq -f    # watch for PXE activity
wwctl node list kvm-node-N    # confirm MAC registration
```

With all eight nodes `idle` and BeeGFS mounted (the storage tier from step 04), proceed to
`06-validate.md` to run the full validation suite.

## Troubleshooting

**Node PXE-boots but gets no image (iPXE error "no filename"):**
The MAC may not be registered in Warewulf. Run `wwctl node list -a` and confirm the node
appears. If missing, re-run `ansible-playbook site.yml --tags register` on the head, then
retry the `add-compute.yml` playbook.

**Node boots old local OS instead of PXE:**
BIOS boot order is wrong — the disk is higher priority than the NIC. Enter RBSU (F9 on G7)
and move the 10G NIC to position 1.

**Slurm shows the node `down` after it boots:**
The node booted successfully but slurmd could not contact slurmctld. Check that the head's
munge service is active (`systemctl is-active munge` on the head) and that the head's
`192.168.5.31` IP is reachable from the compute node.
