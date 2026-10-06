# GPU-node unattended Ubuntu Server install

An autonomous ("touch nothing") Ubuntu Server install for a fresh **gpu-node**, built to
live on the one-stick Ventoy multiboot drive alongside the Rocky node ISOs. Produces a
box that is: minimal Ubuntu Server on the whole internal disk (NVMe/SSD preferred, **never**
the USB stick), DHCP networking, GPU driver by vendor (NVIDIA or AMD/ROCm), Docker +
nvidia-container-toolkit, Apptainer, and an admin user `wohlgemuth` (bender SSH key + sudo).

## Files

| File | What it is |
|------|------------|
| `gpu-node.user-data.tmpl` | The autoinstall config **template** (committed). Contains the placeholder `@@WOHLGEMUTH_PW_HASH@@` — **no real secret is in git** (per the "no passwords in GitHub" rule). |
| `meta-data` | NoCloud meta-data (`instance-id: gpu-node-leela`). |
| `gpu-node.user-data` | The **deployable** config with the real password hash substituted in. **Never commit this.** Produce it at build time (below) into the scratchpad. |

## Identity & label (read before building a second node)

- **Hostname:** `leela`. A random unused Futurama character — `zoidberg` was already taken
  (`128.120.143.117`), the lab also uses `bender` and `fry`. **The hostname is hard-coded,
  so one built stick installs exactly one box named `leela`.** To build another GPU node,
  change `identity.hostname` to another free name and **DNS-check it first**:
  `getent hosts <name>.fiehnlab.ucdavis.edu` → must return nothing. Verified-free candidates
  as of 2026-10-06: `nibbler, hermes, farnsworth, calculon, zapp, kif, amy, scruffy, morbo,
  flexo, roberto, mom, nixon, cubert, lrrr`.
- **Role label:** the install writes `gpu-node` to `/etc/fiehnlab/role` (and the detected GPU
  to `/etc/fiehnlab/gpu`). That's the "label gpu-node" the node identifies itself by.

## Admin user & access

- `wohlgemuth`, member of `sudo` (full sudo) and `docker`.
- SSH is **key-only** (password SSH left off); the account password (the established
  wohlgemuth password, injected at build time — see below) is for the local console / sudo only.
- Authorized key: `ssh-ed25519 …wohlgemuth@bender` (the post-incident bender key).

## Disk safety

`early-commands` runs a Python selector that lists fixed disks, **excludes anything on the
USB transport or flagged removable**, prefers NVMe → other SSD → largest, and writes the
chosen `/dev/…` into `/autoinstall.yaml` (subiquity re-reads it after early-commands). It
**aborts the install** if no eligible fixed disk exists rather than falling through. The
in-file default `storage.match: {ssd: true}` is a second layer — subiquity's `ssd`/`size`
selectors never return the install-media disk. Net: it cannot wipe the Ventoy stick.

## Build the deployable user-data (inject the password hash)

```bash
# Generate the sha512crypt hash from the wohlgemuth password WITHOUT storing either the
# password or the hash in git. Type the password at the prompt (it is not echoed):
read -rs PW
HASH=$(python3 -c "import crypt,sys; print(crypt.crypt(sys.argv[1], crypt.mksalt(crypt.METHOD_SHA512)))" "$PW"); unset PW
# Substitute into a build copy that lives OUTSIDE the repo (e.g. your scratch dir):
sed "s#@@WOHLGEMUTH_PW_HASH@@#${HASH}#" gpu-node.user-data.tmpl > /path/to/scratch/gpu-node.user-data
```

Validate before building the ISO (requires the subiquity repo):

```bash
# syntax + schema
python3 -c "import yaml; yaml.safe_load(open('gpu-node.user-data'))"
python3 subiquity/scripts/validate-autoinstall-user-data.py < gpu-node.user-data
```

## Put it on the stick — two delivery paths

### A. Baked autoinstall ISO (recommended — deterministic under Ventoy)

Mirrors how the Rocky recovery ISO is self-contained: embed the seed in a remastered
Ubuntu live-server ISO and drop that ISO on Ventoy as an ordinary file (no Ventoy plugin,
no injection guesswork).

```bash
sudo apt-get install -y xorriso
mkdir -p ext && sudo xorriso -osirrox on -indev ubuntu-24.04-live-server-amd64.iso -extract / ext
sudo mkdir -p ext/server
sudo cp gpu-node.user-data ext/server/user-data
sudo cp meta-data          ext/server/meta-data
# Add the autoinstall seed to EVERY boot entry (semicolon quoted/escaped for grub):
sudo sed -i 's#---#autoinstall ds=nocloud\\;s=/cdrom/server/ ---#' ext/boot/grub/grub.cfg
# Rebuild a hybrid BIOS+UEFI ISO (reuse the source ISO's boot image layout);
# easiest reliable tool is Canonical's `livefs-editor`, or re-run xorriso with the
# original ISO's -boot options captured via `xorriso -indev <iso> -report_el_torito as_mkisofs`.
```
Then `cp ubuntu-24.04-gpu-node-autoinstall.iso /mnt/ventoy/`.

### B. Ventoy auto_install plugin (fallback)

`ventoy/ventoy.json` on the Ventoy data partition:

```json
{ "auto_install": [
    { "image": "/ubuntu-24.04-live-server-amd64.iso",
      "template": "/ventoy/gpu-node.user-data" } ] }
```
Copy `gpu-node.user-data` to `/ventoy/` on the stick. Ventoy injects `autoinstall ds=nocloud`.
Less deterministic than A for Ubuntu autoinstall; keep as backup.

## MUST verify in QEMU on bender before any real hardware

The disk selector and the grub seed are the risky parts — prove them first (OVMF is
installed on bender):

```bash
# NVMe + a USB-storage stand-in for the Ventoy stick: confirm the install lands on the
# NVMe and the USB device is untouched.
sudo qemu-system-x86_64 -enable-kvm -m 4096 \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file=/tmp/vars.fd \
  -device nvme,drive=d0,serial=nvme0 -drive if=none,id=d0,file=nvme.img,format=raw \
  -drive file=/dev/sdX,format=raw,if=none,id=stick -device usb-storage,drive=stick -usb
# Second run: a single rotational virtio disk only -> confirm the HDD fallback works.
# Third (negative) run: USB stand-in only, no fixed disk -> confirm it ABORTS, never wipes USB.
```

## Secure Boot

Same story as the stick: the NVIDIA DKMS module won't load under Secure Boot in a generic
environment. For the install itself, disable Secure Boot in the BMC/firmware, install, then
re-enable if desired (the NVIDIA driver path may need SB off or a signed/MOK-enrolled module
on the running node — decide per box).
