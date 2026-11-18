# Step 02: Bootstrap the Head Node

**Run from: workstation**

This step OS-installs the head node (kvm-node-12) via IPMI and hands the Ansible control
role to it. You need VLAN 40 access, the Rocky 9 ISO, and IPMI credentials for the head BMC.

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
`ipmitool -I lanplus`. Virtual media (ISO attach) requires the **web iKVM HTML5 console**
at `https://192.168.40.31/` — `ipmitool` alone cannot mount ISOs on this BMC.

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
  Open https://192.168.40.31/ → Remote Control → iKVM/HTML5 → Virtual Media → CD-ROM Image
  and attach: /path/to/Rocky-9-x86_64-minimal.iso
  The kickstart %pre MAC-guard refuses the wrong chassis before any disk wipe.
```

Complete the virtual media attach **before** the node tries to boot from it. The script
has already set the one-time boot device to CD-ROM and cycled power — you have about
30–60 seconds before the BIOS POST completes and tries to boot.

### Virtual media via web iKVM

Open a browser on your workstation at `https://192.168.40.31/`. Accept the self-signed
certificate, log in with your IPMI credentials, navigate to **Remote Control → iKVM/HTML5**
to open the console, then use **Virtual Media → CD-ROM Image** to attach the ISO file.
The iKVM console also lets you watch the install graphically.

> **Remove the virtual CD before the reboot.** The kickstart ends with `reboot`. When you
> see anaconda's "Installation complete" screen (or the SOL console goes quiet and reboots),
> immediately go to **Virtual Media → CD-ROM Image → un-mount** before the node comes back
> up — otherwise it boots back into the installer instead of the freshly installed disk.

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

The install takes 10–20 minutes. When anaconda finishes it **reboots** (the kickstart ends
with `reboot`, not `poweroff` — remove the virtual CD immediately after the install finishes
so the node boots from disk on the automatic restart). The script then instructs you to SSH in:

```bash
# Run from: workstation
ssh -i ~/.ssh/fiehnlab_cluster_ed25519 root@128.120.143.172   # campus uplink
# or on the fabric:
ssh -i ~/.ssh/fiehnlab_cluster_ed25519 root@192.168.5.31
```

> If you haven't added the cluster key to your SSH config yet, see **SSH prep** below.

## Phase 0b: Hand off the control role to the head

Once the head is reachable over SSH, run `handoff.sh` from your workstation. It delivers the
repo to the head, installs Ansible, gives the head a self-SSH key, stages the vault password,
and syntax-checks the preflight:

```bash
# Run from: workstation — defaults to the fabric IP and an rsync of THIS checkout
./bootstrap/handoff.sh
```

> **Use the fabric IP, not the campus IP.** `handoff.sh` defaults to `HEAD=root@192.168.5.31`
> because the workstation is on the `.5` fabric and usually has **no route** to the head's campus
> address (`128.120.143.172`).

> **The repo is private.** By default `handoff.sh` **rsyncs this local checkout** to the head —
> the head has no GitHub credentials, so a `git clone` of a private repo would fail. For a public
> repo (and a head that can reach it), use `SRC_MODE=git REPO=<url> ./bootstrap/handoff.sh`.

`handoff.sh` performs, over SSH:
1. `dnf install -y ansible-core git rsync`
2. rsync this checkout → `/root/cluster` (or `git clone` when `SRC_MODE=git`)
3. generate a head-local root SSH key + self-authorize it — Ansible targets the head at its own
   IP over SSH, so the head must be able to SSH to **itself** (the kickstart only authorizes the
   workstation key)
4. stage `~/.fiehnlab-vault-pass` → the head (if present locally)
5. `ansible-galaxy install -r requirements.yml`
6. `ansible-playbook playbooks/bootstrap-head.yml --syntax-check`

When it completes you will see:

```
Control node is now the head (root@192.168.5.31), repo at /root/cluster (mode=rsync). Next: run site.yml (tutorial 03).
```

### SSH prep (avoids two snags after a reinstall)

A reinstalled head presents a **new SSH host key**, and your agent may offer many identities
(sshd rejects with `MaxAuthTries` before reaching the right one). Clear the stale key and pin
the cluster key once:

```bash
# Run from: workstation
ssh-keygen -R 192.168.5.31              # drop the stale host key from the previous build
cat >> ~/.ssh/config <<'EOF'
Host kvm-node-12 192.168.5.31
    HostName 192.168.5.31
    User root
    IdentityFile ~/.ssh/fiehnlab_cluster_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
EOF
```

## End state

- Rocky 9 installed on kvm-node-12 with UEFI boot.
- Head reachable at `128.120.143.172` (campus) and `192.168.5.31` (fabric).
- Repo delivered to `/root/cluster` on the head (rsync of the workstation checkout by default).
- Ansible and all galaxy roles installed; head self-SSH key + vault password staged.
- All subsequent Ansible runs happen **from the head** — see `03-converge.md`.

## Troubleshooting

**SOL shows a blank blinking cursor after POST:** The BIOS booted the local disk instead of
the virtual CD. Confirm virtual media is attached, then force a one-time CD boot:
`ipmitool -I lanplus -H 192.168.40.31 -U <user> -E chassis bootdev cdrom && ipmitool ... chassis power cycle`

**`%pre` guard aborts with "MAC not found":** You booted the wrong chassis. Power off,
re-check which machine is `192.168.40.31`, and retry.

**`handoff.sh` can't reach the head:** Use the fabric IP (`HEAD=root@192.168.5.31`) — the
workstation usually has no route to the campus IP. If SSH is refused right after a reinstall, the
host key changed: `ssh-keygen -R 192.168.5.31`, then pin the cluster key (see "SSH prep" above).

**`handoff.sh` fails cloning a private repo:** Use the default `rsync` mode (it copies this local
checkout) — only `SRC_MODE=git` clones, and the head has no GitHub credentials for a private repo.

**Brute-force login attempts on the head:** expected — `ens1f0` is a public campus IP. The head
**boots hardened** (the kickstart `%post` writes the SSH policy and installs fail2ban; the common +
head roles keep them converged): key-only from outside, password allowed only for **non-root from
the `.5` fabric**, **root key-only everywhere**, and **fail2ban** bans repeat offenders
(`fail2ban-client status sshd`). The `admin` account is **key-only**: the kickstart stores no
password and locks the account in `%post`, so the `.5`-fabric `PasswordAuthentication yes` has
nothing to satisfy for it. In with the cluster key
(`ssh -i ~/.ssh/fiehnlab_cluster_ed25519 admin@192.168.5.31`). If an iKVM/SOL console login needs a
password, set one deliberately at that moment (`sudo passwd admin`) rather than carrying one in the
kickstart — a committed crypt(3) hash is the offline-attack artifact even when the plaintext is
absent (#269; `scripts/test-kickstart-credentials.sh` fails the gate if one reappears).
