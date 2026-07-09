# Step 05: Provision Compute Nodes

**Run from: workstation** (IPMI power control) and **head** (status verification)

This step PXE-boots all eight compute nodes into the Warewulf golden image. Registration
into Warewulf + Slurm already happened during the head converge (step 03); compute is
**stateless**, so provisioning is just "PXE-boot into the image." Drive the IPMI power/PXE
from the **workstation** with `bootstrap/power-compute.sh` (it owns the `.40.x` BMC VLAN that the
head can't route to), then watch nodes reach `idle` in Slurm from the head.

> The single-node Ansible path `playbooks/add-compute.yml` still exists for reviving one node
> (it also asserts the MAC + re-runs Warewulf registration); see "Single-node / node-7 revival" below.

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
5. Save and power off. `power-compute.sh` will power it on correctly.

For kvm-node-9 (Supermicro fat node): BIOS → Boot → set PXE on `enp7s0f0` (I350 first port) first.

## Provision all compute nodes (workstation)

Run `bootstrap/power-compute.sh` from the workstation. It sets a one-time PXE boot + powers on each
node via IPMI, then (`WAIT=1`) polls `sinfo` on the head until every node reaches `idle`. Credentials
come from the environment and are never stored:

```bash
# Run from: workstation
IPMI_USER=<bmc-user> IPMI_PASSWORD='<pass>' WAIT=1 ./bootstrap/power-compute.sh
```

- `NODES="1 3 4 5 6 7 8 9"` (default = all compute). For one node: `NODES="7"`.
- `ACTION=on|off|status|cycle` (default `on`; use `cycle` to reboot a running node onto a fresh image).
- BMC mapping: `192.168.40.(19+N)` → node-1 `.40.20` … node-9 `.40.28`.
- Without `WAIT=1` it's fire-and-forget; watch progress from the head with `ssh root@192.168.5.31 sinfo`.

Compute is stateless: booting a node re-images it from the head's golden image — it never wipes a
stateful disk. The local NVMe is initialized by the ignition overlay (swap + `/localscratch`); shared
`/home`, `/scratch`, `/opt/ohpc/pub` come from BeeGFS (configured automatically during step 03 register).

## Single-node / node-7 revival

To provision just one node (e.g. reviving node-7), use `NODES`:

```bash
# Run from: workstation
IPMI_USER=<bmc-user> IPMI_PASSWORD='<pass>' NODES="7" WAIT=1 ./bootstrap/power-compute.sh
```

node-7's PXE MAC (fabric NIC `ens2f0`, IP `192.168.5.26`, BMC `192.168.40.26`) is already in
`inventory/macs.csv` (PR #33). The legacy single-node Ansible path also works and additionally
asserts the MAC + re-runs Warewulf registration:

```bash
# Run from: workstation
IPMI_USER=<bmc-user> IPMI_PASSWORD='<pass>' \
  ansible-playbook ansible/playbooks/add-compute.yml -e node=kvm-node-7 -e confirm=yes
```

## Verify all compute nodes are idle

Once all eight nodes have been added, confirm from the head:

```bash
# Run from: head
sinfo
```

Expected output: all eight compute nodes showing `idle` in the `compute` partition.
Example:

```
PARTITION AVAIL  TIMELIMIT   NODES  STATE NODELIST
compute*     up 30-00:00:00      8   idle kvm-node-[1,3-9]
mpi          up 30-00:00:00      7   idle kvm-node-[1,3-8]
bigmem       up 30-00:00:00      1   idle kvm-node-9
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
retry `power-compute.sh` (or `add-compute.yml`).

**Node boots old local OS instead of PXE:**
BIOS boot order is wrong — the disk is higher priority than the NIC. Enter RBSU (F9 on G7)
and move the 10G NIC to position 1.

**Slurm shows the node `down` after it boots:**
The node booted successfully but slurmd could not contact slurmctld. Check that the head's
munge service is active (`systemctl is-active munge` on the head) and that the head's
`192.168.5.31` IP is reachable from the compute node.
