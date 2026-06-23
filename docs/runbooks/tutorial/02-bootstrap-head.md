# Step 02: Bootstrap the Head Node

**Run from: workstation**

This step OS-installs the head node (kvm-node-12) via IPMI and hands the Ansible control
role to it. You need br40 access, the Rocky 9 ISO, and IPMI credentials for the head BMC.

## Head node facts

| Item | Value |
|------|-------|
| Hostname | kvm-node-12 |
| BMC address | **192.168.40.31** |
| BMC type | Supermicro IPMI 2.0 (ATEN) |
| Campus IP | 128.120.143.172 (ens1f0, 10G) |
| Cluster fabric IP | 192.168.5.31 (ens1f1, 10G) |
| Kickstart | `provision/kickstart/head-kvm-node-12.ks` |

The head BMC is a Supermicro IPMI 2.0 unit. Power control and SOL are driven by
`ipmitool -I lanplus`. Virtual media (ISO attach) requires either **SMCIPMITool**
(`wsiso mount`) or the **web iKVM HTML5 console** at `https://192.168.40.31/` —
`ipmitool` alone cannot mount ISOs on this BMC.

## Phase 0a: Install Rocky 9 on the head

`install-head.sh` does three things: it **serves the kickstart** so anaconda can fetch it (a
stock ISO carries none — without this anaconda drops to the interactive graphical installer),
prints the **manual virtual-media** step it cannot perform headlessly, and sets one-time CD boot
+ power-cycles the head. Run it with IPMI credentials in the environment — never stored in any file:

```bash
# Run from: workstation
IPMI_USER=<user> \
IPMI_PASSWORD='<pass>' \
ISO=/path/to/Rocky-9-x86_64-minimal.iso \
SMCIPMITOOL=/opt/smcipmitool/SMCIPMITool \
./bootstrap/install-head.sh
```

The **minimal ISO is sufficient** — the head kickstart does a network install (packages come from
`dl.rockylinux.org`), so the ISO only has to provide the installer. By default the script serves
the kickstart over HTTP on the workstation's `192.168.5.x` (cluster-fabric) address — which the head
can reach during install — and prints the exact `inst.ks=` line to add at the GRUB menu. Its output
looks like:

```
Serving kickstart at http://192.168.5.130:8000/head-kvm-node-12.ks (http server pid 12345)

AT THE GRUB MENU: ... append:  inst.ks=http://192.168.5.130:8000/head-kvm-node-12.ks ip=dhcp

Step 1 (manual — this ATEN BMC can't script virtual media): attach the ISO as a virtual CD:
    SMCIPMITool 192.168.40.31 "<user>" '<pass>' wsiso mount "/path/to/Rocky-9.iso"
  ...or via web iKVM at https://192.168.40.31/ (Virtual Media > attach the ISO).
```

Complete the virtual media attach **before** the node tries to boot from it. The script
has already set the one-time boot device to CD-ROM and cycled power — you have about
30–60 seconds before the BIOS POST completes and tries to boot.

### Virtual media via SMCIPMITool

```bash
# Run from: workstation
/opt/smcipmitool/SMCIPMITool 192.168.40.31 "<user>" '<pass>' \
  wsiso mount "/path/to/Rocky-9-x86_64-dvd.iso"
```

### Virtual media via web iKVM

Open a browser on your workstation at `https://192.168.40.31/`. Accept the self-signed
certificate, log in with your IPMI credentials, navigate to **Remote Control → iKVM/HTML5**
to open the console, then use **Virtual Media → CD-ROM Image** to attach the ISO file.
The iKVM console also lets you watch the install graphically.

### Feed anaconda the kickstart

A stock Rocky ISO carries no kickstart, so anaconda boots straight into the **graphical
installer**. To run unattended you must point it at the kickstart `install-head.sh` is serving.
After the head boots the virtual CD, at the **GRUB menu**:

1. Highlight **"Install Rocky Linux 9"** and press **`e`** to edit.
2. Append to the line starting with `linux` (or `linuxefi`) — use the exact URL the script printed
   (its `192.168.5.x` address):

   ```
   inst.ks=http://192.168.5.130:8000/head-kvm-node-12.ks ip=dhcp
   ```

3. Press **Ctrl-X** (or F10) to boot. anaconda fetches the kickstart and installs unattended.

**Fully unattended (no GRUB edit):** run the script with `EMBED=1` to bake the kickstart into a
copy of the ISO with `mkksiso` (needs `dnf install lorax`), then mount the generated
`*-ks-kvm-node-12.iso` instead of the stock ISO — the install then needs no boot-time arguments.

> **If you land in the graphical installer, the kickstart was not delivered.** Recheck the
> `inst.ks=` URL is reachable from the head (`curl` it from another `.5` host) and that you edited
> the correct boot entry. Stop the HTTP server once packages start downloading:
> `pkill -f 'http.server 8000'`.

## Watch the installation over SOL

Open a second terminal and attach the Serial-Over-LAN console to watch anaconda:

```bash
# Run from: workstation
ipmitool -I lanplus -H 192.168.40.31 -U <user> -E sol activate
# IPMI_PASSWORD must be set in the environment, or use -P '<pass>'
```

The kickstart (`provision/kickstart/head-kvm-node-12.ks`) runs unattended. Its `%pre`
MAC guard verifies that the 10G NIC MAC `0c:c4:7a:6b:70:db` is present before allowing
any disk wipe — if you accidentally boot the wrong machine, the install halts safely.

The install takes 10–20 minutes. When anaconda finishes it powers off. The script then
instructs you to SSH in:

```bash
# Run from: workstation
ssh root@128.120.143.172    # campus uplink — available immediately after first boot
# or on the fabric:
ssh root@192.168.5.31
```

## Phase 0b: Hand off the control role to the head

Once the head is up and reachable over SSH, run `handoff.sh` from your workstation.
This clones the repo onto the head, installs Ansible, and verifies the playbook syntax:

```bash
# Run from: workstation
HEAD=root@128.120.143.172 \
REPO=<this-repo-git-url> \
./bootstrap/handoff.sh
```

`handoff.sh` performs these steps on the head via SSH:
1. `dnf install -y ansible-core git`
2. `git clone --branch main <REPO> /root/cluster`
3. `ansible-galaxy install -r requirements.yml`
4. `ansible-playbook playbooks/bootstrap-head.yml --syntax-check`

When it completes you will see:

```
Control node is now the head (root@128.120.143.172), repo at /root/cluster. Next: run site.yml (see tutorial 03).
```

## End state

- Rocky 9 installed on kvm-node-12 with UEFI boot.
- Head reachable at `128.120.143.172` (campus) and `192.168.5.31` (fabric).
- Repo cloned at `/root/cluster` on the head.
- Ansible and all galaxy roles installed.
- All subsequent Ansible runs happen **from the head** — see `03-converge.md`.

## Troubleshooting

**SOL shows a blank blinking cursor after POST:** The BIOS booted the local disk instead of
the virtual CD. Confirm virtual media is attached, then force a one-time CD boot:
`ipmitool -I lanplus -H 192.168.40.31 -U <user> -E chassis bootdev cdrom && ipmitool ... chassis power cycle`

**`%pre` guard aborts with "MAC not found":** You booted the wrong chassis. Power off,
re-check which machine is `192.168.40.31`, and retry.

**`handoff.sh` fails on git clone:** Confirm the head can reach the repo URL (campus DNS
and routing are up on ens1f0). Try `ssh root@128.120.143.172 curl -sI <repo-host>`.
