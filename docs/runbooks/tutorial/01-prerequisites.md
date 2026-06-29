# Step 01: Prerequisites

**Run from: workstation**

Before touching any hardware, confirm every item in this checklist. Most failures during
Phase 0 trace back to a missing tool, an unfilled variable, or a MAC not in `macs.csv`.

## 1. Workstation tooling

Install the following on your workstation (the machine with br40 access):

```bash
# Run from: workstation

# Ansible core + lint
pip install --user ansible-core ansible-lint

# IPMI tool — drives power and SOL console
# Fedora/RHEL:
dnf install -y ipmitool
# Debian/Ubuntu:
# apt-get install -y ipmitool

# Git
dnf install -y git    # or apt-get / brew

# SMCIPMITool (Supermicro virtual media helper — needed for head install)
# Download from https://www.supermicro.com/en/solutions/management-software/ipmi-utilities
# Extract to /opt/smcipmitool/ so the binary is at /opt/smcipmitool/SMCIPMITool
# (or anywhere on PATH; install-head.sh reads the SMCIPMITOOL env var)
```

Verify tools are present:

```bash
# Run from: workstation
ansible --version
ipmitool --version
git --version
/opt/smcipmitool/SMCIPMITool 2>&1 | head -1    # should print version banner
```

The web iKVM HTML5 console is an alternative to SMCIPMITool for attaching the ISO —
point a browser at `https://192.168.40.31/` and use Virtual Media → CD-ROM Image.
Either method works; SMCIPMITool is scriptable, iKVM is interactive.

## 2. Clone the repo

```bash
# Run from: workstation
git clone <this-repo-url> ~/cluster
cd ~/cluster
```

## 3. Configure group_vars

Open `ansible/group_vars/all/main.yml` and confirm the following fields match your
environment. Most are already filled from the preflight capture (see `docs/runbooks/preflight.md`):

| Variable | Expected value | Status |
|----------|---------------|--------|
| `cluster_gateway` | `192.168.5.1` | filled |
| `cluster_dns` | `["192.168.5.1"]` | filled |
| `head_ip` | `192.168.5.31` | filled |
| `head_public_ip` | `128.120.143.172` | filled |
| `cluster_users` | list of `{name, uid, comment, pubkeys: [<key>]}` dicts — in `group_vars/all/users.yml` | add your users |
| `ecr_account_id` | your AWS account ID (12 digits) | fill if using ECR |
| `ecr_region` | e.g. `us-west-2` | fill if using ECR |

The `cluster_users` list drives account creation on all stateful nodes and syncs into the
Warewulf compute image. Leave it empty for the initial build; add users in step 07.

## 4. Create the Ansible vault

The vault holds `vault_slurmdbd_db_password` and `vault_beegfs_conn_auth`. Create it once:

```bash
# Run from: workstation
cp ansible/group_vars/all/vault.yml.example ansible/group_vars/all/vault.yml
# Edit vault.yml — set both secret values (strong random strings)
ansible-vault encrypt ansible/group_vars/all/vault.yml
# You will be prompted for a vault password — save it to:
echo 'your-vault-password' > ~/.fiehnlab-vault-pass
chmod 600 ~/.fiehnlab-vault-pass
```

The vault password file path is set in `ansible/ansible.cfg` (`vault_password_file`).
Never commit the plaintext vault or the password file.

## 5. Verify inventory/macs.csv has every node

The MAC inventory drives Warewulf registration. Confirm the file has a row with
`proposed_provisioning=yes` for each compute node, including kvm-node-7:

```bash
# Run from: workstation
python3 -c "import csv; [print(r['node'], r['pxe_mac']) for r in csv.DictReader(open('inventory/macs.csv')) if r['proposed_provisioning']=='yes' and r['pxe_mac']]"
```

Expected output includes one `ens2f0` (10G) entry per node. The kvm-node-7 entry uses
the fabric NIC MAC `192.168.5.26` as its reserved IP and its PXE MAC is in the `.26`
row — it is already recorded in `macs.csv` as of PR #33.

The full set of provisioning MACs:

| Node | PXE NIC | PXE MAC (permanent) |
|------|---------|---------------------|
| kvm-node-1 | ens2f0 | 78:e3:b5:f5:27:f0 |
| kvm-node-3 | ens2f0 | 78:e3:b5:f5:ec:a8 |
| kvm-node-4 | ens2f0 | 78:e3:b5:f5:bc:20 |
| kvm-node-5 | ens2f0 | 80:c1:6e:aa:12:e8 |
| kvm-node-6 | ens2f0 | 78:e3:b5:f5:ec:e0 |
| kvm-node-7 | ens2f0 | (see macs.csv — `.26` row, `proposed_provisioning=yes`) |
| kvm-node-8 | ens2f0 | (see macs.csv) |
| kvm-node-9 | enp7s0f0 | 00:25:90:4f:51:0c |

## 6. Confirm workstation br40 access

The BMC subnet is `192.168.40.0/24`. Verify you can reach the head BMC:

```bash
# Run from: workstation
ping -c3 192.168.40.31
ipmitool -I lanplus -H 192.168.40.31 -U <user> -P '<pass>' chassis status
```

A `System Power State: on/off` response confirms IPMI access. If this fails, check
that the workstation has an interface on the br40 bridge and the BMC is powered.

## 7. Have the Rocky 9 ISO ready

The head install uses a DVD ISO as virtual media. Confirm the path:

```bash
# Run from: workstation
ls -lh /path/to/Rocky-9-x86_64-dvd.iso
# Should be ~9–10 GB and sha256-verified against the official Rocky checksum
```

Once all items above are confirmed, proceed to `02-bootstrap-head.md`.
