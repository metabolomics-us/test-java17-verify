# BMC (IPMI / iLO) access

## State of play

- The BMC passwords were lost in 2026-11. The BMCs themselves are fine.
- The Supermicro hosts (head kvm-node-12, storage kvm-node-10/11, eclipse) have
  `/dev/ipmi0`, so their BMC accounts are reset **in-band**, with no old
  password: `roles/bmc`.
- The compute nodes (HP DL360 G7 / iLO 3, except kvm-node-9 = Supermicro X9) are
  stateless Warewulf nodes. Their BMC account is written at each boot by the
  wwinit script `50-ipmi.ww` from Warewulf's per-profile IPMI values:
  `roles/warewulf_ipmi`.
- **The head has no path to VLAN 40** (192.168.40.0/24, BMCs untagged, gateway
  .1) until a switch/cabling change is made. Until then the compute BMCs are
  only reachable from the VLAN 40 workstation. The head's own BMC
  (192.168.40.31) is not reachable from the head either, but is managed in-band.
- One admin user (`bmc_admin_user`, default `ADMIN`) and one 16-character
  alphanumeric password (X9 BMC limit) for every BMC. The password is
  `vault_bmc_admin_password` in the whole-file-encrypted
  `ansible/group_vars/all/vault_bmc.yml` (see `vault.yml.example`).
  Create it first: `cd ansible && ansible-vault create group_vars/all/vault_bmc.yml`.
  Only the password slot of the admin user is touched; other users are left alone.

## Apply

```
cd ansible
ansible-playbook site.yml --tags bmc --check --diff   # safe dry run
ansible-playbook site.yml --tags bmc
```

`--tags bmc` runs `bmc` on head + storage hosts and `warewulf_ipmi` on the head.

- `bmc`: installs ipmitool, loads `ipmi_si`/`ipmi_devintf` if `/dev/ipmi0` is
  missing, finds the slot of `bmc_admin_user` on `bmc_channel` (1), tests the
  vaulted password and only if it fails sets it, then makes sure the user is
  enabled with call-in/IPMI/link access at administrator privilege. It fails
  clearly if the user does not exist. On the head it also writes
  `/etc/fiehnlab/bmc-admin` (root:root 0600) for the power scripts.
  Passwords reach ipmitool as an argument (in-band ipmitool has no other
  form), so they are visible in the process list for milliseconds; every task
  carrying them is `no_log`.
- `warewulf_ipmi`: sets on the `default` profile the ipmi user, password,
  netmask 255.255.255.0, gateway 192.168.40.1, interface `lanplus`, write
  `true` (`bmc_warewulf_write`), and per node `ipaddr` 192.168.40.(19+N) for
  each node in `bmc_compute_nodes`. It reads `wwctl ... list -a` and only sets
  what differs, then rebuilds overlays if anything changed.

## Compute nodes pick up credentials on reboot

Nothing reaches a compute BMC until that node reboots. Do it one node at a
time, and test **one node first** (unverified for iLO 3, see below):

```
scontrol reboot nextstate=DOWN reason="bmc credentials" kvm-node-5   # after it drains
# when it is back, restore it:
scontrol update nodename=kvm-node-5 state=resume
```

Nodes that were already drained for another reason (the FlashEIC / denoise hosts
kvm-node-7/8) must keep their drain: re-apply it with their original reason
instead of `resume`.

`50-ipmi.ww` writes the account into **user slot 2**. That is ADMIN on
Supermicro; for iLO 3 the slot numbering, `user set name` support and the
16-vs-20 byte password test have not been confirmed. Check the first node
before rolling the rest.

## Enable the head's VLAN-40 leg

1. Patch a spare NIC on the head (not `head_cluster_nic`, ens1f1) to a switch
   port that carries VLAN 40. Which NIC and which port is a decision for whoever
   does the cabling: eno1 has no carrier, eno2 is up for another purpose.
2. In `ansible/host_vars/kvm-node-12.yml` set `bmc_head_iface: <nic>`; set
   `bmc_head_vlan_id: 40` only if the port is a tagged trunk (empty = access
   port). `bmc_head_address` defaults to 192.168.40.250/24.
3. `ansible-playbook site.yml --tags bmc`. The connection `bmc-vlan40` has no
   gateway and is never-default, so the head's default route does not change.

While `bmc_head_iface` is empty those tasks skip with a message.

## Verify

```
ipmitool -I lanplus -H 192.168.40.<19+N> -U ADMIN -E chassis power status   # IPMI_PASSWORD from env
```

or, from the head with the leg up (credentials from `/etc/fiehnlab/bmc-admin`):
`sudo ./scripts/ipmi-power.sh status` and `sudo ACTION=status ./bootstrap/power-compute.sh`.
Both scripts take `IPMI_USER`/`IPMI_PASSWORD` from the environment first, and
the file only for what is unset.

## Physical fallback

If in-band or Warewulf cannot restore access:

- **HP DL360 G7 / iLO 3**: the iLO 3 security override switch is on the system
  maintenance switch block of the system board. With the server powered off and
  unplugged, set it, power up, open iLO without credentials to set a new
  password, then restore the switch. **The switch number and position are not
  confirmed here**: HPE forum posts disagree (one suggests SW1; another cites a
  different switch) and I found no official page to cite. Take them from the
  maintenance and service guide for the DL360 G7 and the label on the server
  hood. Alternative: iLO RBSU factory reset from the F8 screen at boot.
  Sources (community, not authoritative):
  <https://community.hpe.com/t5/ProLiant-Servers-ML-DL-SL/dl360-g7-password-reset/td-p/6738395>,
  <https://community.hpe.com/t5/server-management-remote-server/determining-status-of-security-override/m-p/4083032/highlight/true>.
- **Supermicro BMC reset**: from the host OS, `ipmicfg -fd` or
  `ipmitool raw 0x3c 0x40` factory-resets the BMC (wipes all users and
  settings); `ipmitool mc reset cold` only reboots it. X9 and older return to
  ADMIN/ADMIN; X10 boards made after Nov 2019 may use a per-board sticker
  password instead. Then re-run `--tags bmc`. Sources:
  <https://www.supermicro.com/en/support/BMC_Unique_Password>,
  <https://cmpadden.github.io/blog/reset-ipmi-password-from-host-os>.
  Verify the exact procedure for the board in the vendor manual before use.
