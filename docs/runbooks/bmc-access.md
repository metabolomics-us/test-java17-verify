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
- One admin user (`bmc_admin_user`, default `ADMIN`) and **two** 16-character
  alphanumeric passwords (X9 BMC limit), both in the whole-file-encrypted
  `ansible/group_vars/all/vault_bmc.yml` (see `vault.yml.example`):
  - `vault_bmc_admin_password` -> head + storage BMCs, set in-band by `roles/bmc`.
    It never leaves the head.
  - `vault_bmc_compute_password` -> the compute BMCs, set through Warewulf.
  Why two: Warewulf renders `Ipmi.Password` into the wwinit overlay, which is
  served over **unauthenticated HTTP** (`warewulf.conf` `secure: false`) to every
  compute node, including the web-exposed kvm-node-7/8. The compute BMC
  credentials are therefore **readable on the fabric**; a leak must not also
  open the head's and storage nodes' BMCs. Only the password slot of the admin
  user is touched; other users are left alone.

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
  `/etc/fiehnlab/bmc-admin` (root:root 0600) with `IPMI_USER` and
  `IPMI_PASSWORD` (the **compute** credentials, read by
  `bootstrap/power-compute.sh` and `scripts/ipmi-power.sh`, which only target
  compute BMCs) and `IPMI_ADMIN_PASSWORD` (head/storage; no script reads it).
  The scripts parse the file with sed rather than sourcing it.
  Passwords reach ipmitool as an argument (in-band ipmitool has no other
  form), so they are visible in the process list for milliseconds. **Accepted
  risk**: the head has non-admin local users and `/proc` is not mounted with
  `hidepid`, so such a user could catch it during a run. Follow-up: mount
  `/proc` with `hidepid=2` (not done here). Every task carrying them is `no_log`.
- `warewulf_ipmi`: sets on the `default` profile the ipmi user, the
  **compute** password, netmask 255.255.255.0, gateway 192.168.40.1, interface
  `lanplus`; write stays `false` on the profile (`bmc_warewulf_write`). Per
  node it sets `ipaddr` 192.168.40.(19+N) for each node in `bmc_compute_nodes`,
  and `--ipmiwrite=true` only for the canary nodes in `bmc_warewulf_write_nodes`
  (default `[]`). It reads `wwctl ... list -a` and only sets what differs, then
  rebuilds overlays if anything changed.

## Compute nodes: canary first, then widen

Nothing reaches a compute BMC until that node reboots, and the profile does not
enable writing at all. `50-ipmi.ww` **hard-codes channel 1 and user slot 2**;
iLO often uses channel 2, so on iLO 3 it may configure the wrong LAN channel or
overwrite the wrong user. This is unverified, hence a canary:

1. Check first that the static BMC addresses `.20`-`.28` are outside the
   VLAN 40 DHCP pool (the head's BMC received `.31` via DHCP, so a pool exists).
   **Not verified**; look at the DHCP server's range before the canary.
2. Pick one **drained** node (not 7/8) and set `bmc_warewulf_write_nodes: [5]`
   (node number) in group_vars; `ansible-playbook site.yml --tags bmc`.
3. Reboot it and restore it:
   ```
   scontrol reboot nextstate=DOWN reason="bmc canary" kvm-node-5   # after it drains
   scontrol update nodename=kvm-node-5 state=resume                # when it is back
   ```
4. From the node (in-band) check the result: `ipmitool lan print 1` and
   `ipmitool lan print 2` (which channel holds the address 192.168.40.24?),
   `ipmitool user list 1` / `user list 2` (is slot 2 `ADMIN`, and are slots
   other than 2 untouched?). If it landed on the wrong channel or slot, stop and
   fix before widening.
5. Verify remotely (see below), then add more nodes to the list, a few at a
   time. Nodes already drained for another reason (the FlashEIC / denoise hosts
   kvm-node-7/8) keep their drain: re-apply it with its original reason.

A node removed from `bmc_warewulf_write_nodes` keeps `Ipmi.Write=true`; clear it
with `wwctl node set --yes --ipmiwrite=false kvm-node-N`.

**After rollout**, to stop serving the compute password to the fabric at all,
clear it: `wwctl profile set --yes default --ipmipass=UNDEF` (and
`--ipmiwrite=UNDEF` on the nodes), then `wwctl overlay build`. The BMCs keep
what was written. Note a later `--tags bmc` run puts the password back; remove
`warewulf_ipmi` from your runs or set the profile values aside deliberately.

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
