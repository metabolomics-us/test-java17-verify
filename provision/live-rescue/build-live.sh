#!/bin/bash
# fiehnlab-live: remaster an Ubuntu 24.04 Desktop LIVE ISO into a portable
# workstation + rescue/diagnostic tool (boots from USB to GNOME, amnesic).
#
# Image #4 in this repo. See README.md in this directory for the full
# design writeup (layer choice, what's baked vs. on-demand, deferrals).
#
# Pipeline (all of it proven against ubuntu-24.04.5.1-desktop-amd64.iso):
#   1. Extract casper/{minimal,minimal.standard,minimal.standard.live}.squashfs
#      from the base ISO. The live boot chain is driven by
#      casper/conf.d/default-layer.conf -> LAYERFS_PATH=minimal.standard.live.squashfs,
#      which casper's own initrd script expands into the dotted-parent chain
#      minimal -> minimal.standard -> minimal.standard.live. We modify ONLY
#      the top (live) layer; minimal/minimal.standard are mounted read-only
#      as overlayfs lowers, never touched.
#   2. overlayfs: lowerdir=minimal.standard:minimal, upperdir/workdir on an
#      ext4 loop image (NOT the host's zfs - overlayfs whiteouts/xattrs on
#      zfs are not reliable), upperdir seeded by unsquashfs'ing the original
#      live layer so we *add to* it rather than replace it.
#   3. chroot into the merged view, apt-mark hold the running kernel
#      (linux-image/-modules for the booted uname -r, since casper/vmlinuz
#      is fixed and can't be rebuilt), divert update-initramfs to /bin/true
#      (we never touch casper/initrd), block service starts via
#      policy-rc.d, install the payload (see payload_* functions below).
#   4. mksquashfs the upper dir back into minimal.standard.live.squashfs
#      (same xz/131072 settings as the original), regenerate
#      minimal.standard.live.{manifest,size} and the top-level md5sum.txt
#      for just the changed files.
#   5. xorriso -indev SRC -outdev OUT -boot_image any replay -map ...
#      rebuilds a hybrid BIOS+UEFI ISO without touching El Torito/GPT by
#      hand.
#
# Idempotent-ish: safe to re-run against the same WORK dir; apt/curl steps
# skip-or-reinstall sanely. NOT safe to run two builds against the same
# WORK dir concurrently (shared loop devices/mounts).
#
# Usage:
#   sudo -n true   # this script needs passwordless sudo for mount/chroot/squashfs
#   ./build-live.sh --base-iso /path/to/ubuntu-24.04.5.1-desktop-amd64.iso \
#                    --out /path/to/fiehnlab-live-v1.iso \
#                    --work /path/to/scratch-workdir \
#                    [--phase0-only] [--bake-model qwen2.5-coder:7b] [--skip-rescue-tools]
#
set -uo pipefail

# ============================================================================
# Config / args
# ============================================================================
BASE_ISO=""
OUT_ISO=""
WORK=""
PHASE0_ONLY=false
SKIP_RESCUE_TOOLS=false
BAKE_MODEL=""           # e.g. qwen2.5-coder:7b ; empty = don't bake (default, see README)
PHASE0_PKG="htop"       # the walking-skeleton proof package

usage() {
  cat <<'EOF'
Usage: build-live.sh --base-iso ISO --out OUT_ISO --work WORKDIR [options]

Required:
  --base-iso PATH     Ubuntu 24.04 Desktop ISO to remaster
  --out PATH           Output ISO path (NOT inside the git repo)
  --work PATH          Scratch work directory (NOT inside the git repo;
                        needs ~15-20GB free, must support loop mounts)

Options:
  --phase0-only         Only prove the pipeline (install $PHASE0_PKG, repack,
                         stop). Use this before trusting a modified pipeline.
  --skip-rescue-tools    Skip the curated forensic/rescue apt list (faster
                         iteration while developing the dev/AI payload).
  --bake-model NAME      ollama pull NAME into the image (default: don't -
                         ships fiehnlab-pull-model instead, see README).
  -h, --help             This.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --base-iso) BASE_ISO="$2"; shift 2 ;;
    --out) OUT_ISO="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    --phase0-only) PHASE0_ONLY=true; shift ;;
    --skip-rescue-tools) SKIP_RESCUE_TOOLS=true; shift ;;
    --bake-model) BAKE_MODEL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

[ -n "$BASE_ISO" ] && [ -f "$BASE_ISO" ] || { echo "ERROR: --base-iso required and must exist" >&2; exit 1; }
[ -n "$OUT_ISO" ] || { echo "ERROR: --out required" >&2; exit 1; }
[ -n "$WORK" ] || { echo "ERROR: --work required" >&2; exit 1; }
sudo -n true 2>/dev/null || { echo "ERROR: passwordless sudo required (mount/chroot/squashfs)" >&2; exit 1; }

M="$WORK/mnt/merged"
LOWER_MIN="$WORK/mnt/lower-minimal"
LOWER_STD="$WORK/mnt/lower-standard"
UPPER_IMG="$WORK/work.img"
UPPER_MNT="$WORK/mnt/work-ext4"
L=/var/log/fiehnlab-live-build.log   # inside the chroot

mkdir -p "$WORK" "$M" "$LOWER_MIN" "$LOWER_STD" "$UPPER_MNT"
cd "$WORK" || exit 1

log(){ echo "[$(date -Is)] $*"; }

# ============================================================================
# Phase 0 helpers: extract layers, build the overlay, chroot hygiene
# ============================================================================

extract_layers() {
  log "extracting casper squashfs layers + grub/md5sum metadata"
  for f in minimal minimal.standard minimal.standard.live; do
    [ -f "$f.squashfs" ] && continue
    xorriso -osirrox on -indev "$BASE_ISO" -extract "/casper/$f.squashfs" "./$f.squashfs"
  done
  for f in /boot/grub/grub.cfg:grub.cfg.orig /md5sum.txt:md5sum.txt.orig \
           /casper/minimal.manifest:minimal.manifest.orig \
           /casper/minimal.standard.manifest:minimal.standard.manifest.orig; do
    src="${f%%:*}"; dst="${f##*:}"
    [ -f "$dst" ] && continue
    xorriso -osirrox on -indev "$BASE_ISO" -extract "$src" "./$dst" 2>&1 | tail -2
  done
}

setup_overlay() {
  log "building the overlay (upper/work on an ext4 loop image, not zfs)"
  if ! findmnt -n "$UPPER_MNT" >/dev/null 2>&1; then
    if [ ! -f "$UPPER_IMG" ]; then
      sudo -n truncate -s 40G "$UPPER_IMG"
      sudo -n mkfs.ext4 -q -F "$UPPER_IMG"
    fi
    sudo -n mount -o loop "$UPPER_IMG" "$UPPER_MNT"
  fi
  sudo -n mkdir -p "$UPPER_MNT/upper" "$UPPER_MNT/work"
  if [ ! -e "$UPPER_MNT/upper/usr" ]; then
    log "seeding upper from the original live layer (unsquashfs)"
    sudo -n unsquashfs -f -d "$UPPER_MNT/upper" minimal.standard.live.squashfs
  fi
  findmnt -n "$LOWER_MIN" >/dev/null 2>&1 || sudo -n mount -o loop,ro minimal.squashfs "$LOWER_MIN"
  findmnt -n "$LOWER_STD" >/dev/null 2>&1 || sudo -n mount -o loop,ro minimal.standard.squashfs "$LOWER_STD"
  findmnt -n "$M" >/dev/null 2>&1 || sudo -n mount -t overlay overlay \
    -o "lowerdir=$LOWER_STD:$LOWER_MIN,upperdir=$UPPER_MNT/upper,workdir=$UPPER_MNT/work,index=off,metacopy=off,redirect_dir=off,xino=off" \
    "$M"
}

chroot_enter() {
  log "chroot hygiene: binds, resolv.conf, policy-rc.d, initramfs diversion, kernel hold"
  sudo -n mount --bind /dev "$M/dev"
  sudo -n mount --bind /dev/pts "$M/dev/pts"
  sudo -n mount -t proc proc "$M/proc"
  sudo -n mount -t sysfs sysfs "$M/sys"
  sudo -n mount --bind /run "$M/run"
  [ -f "$WORK/resolv.conf.orig.bak" ] || sudo -n cp -a "$M/etc/resolv.conf" "$WORK/resolv.conf.orig.bak" 2>/dev/null || true
  sudo -n rm -f "$M/etc/resolv.conf"
  sudo -n cp /etc/resolv.conf "$M/etc/resolv.conf"
  sudo -n bash -c "printf '#!/bin/sh\nexit 101\n' > '$M/usr/sbin/policy-rc.d'"
  sudo -n chmod +x "$M/usr/sbin/policy-rc.d"
  sudo -n chroot "$M" dpkg-divert --local --rename --add /usr/sbin/update-initramfs 2>/dev/null || true
  sudo -n ln -sf /bin/true "$M/usr/sbin/update-initramfs"
  # Hold exactly the kernel packages matching the booted live kernel (the
  # one casper/vmlinuz + casper/initrd actually boot) so nothing in the
  # payload can bump them and desync lib/modules from vmlinuz.
  sudo -n chroot "$M" bash -c 'apt-mark hold $(dpkg -l | awk "/^.i  linux-(image|modules)-[0-9]/{print \$2}") 2>&1' || true
}

chroot_exit() {
  log "chroot cleanup: undo diversion/policy-rc.d/resolv.conf, unmount binds"
  sudo -n rm -f "$M/usr/sbin/update-initramfs"
  sudo -n chroot "$M" dpkg-divert --local --rename --remove /usr/sbin/update-initramfs 2>/dev/null || true
  sudo -n rm -f "$M/usr/sbin/policy-rc.d"
  sudo -n rm -f "$M/etc/resolv.conf"
  if [ -s "$WORK/resolv.conf.orig.bak" ]; then
    sudo -n cp -a "$WORK/resolv.conf.orig.bak" "$M/etc/resolv.conf"
  else
    sudo -n ln -sf ../run/systemd/resolve/stub-resolv.conf "$M/etc/resolv.conf" 2>/dev/null || true
  fi
  for d in run sys proc dev/pts dev; do sudo -n umount -R "$M/$d" 2>/dev/null || true; done
  # Safety: never rm -rf a workdir with live bind mounts still attached.
  if findmnt -R "$M" | grep -vq "^$M\$" 2>/dev/null; then
    echo "WARNING: $M still has mounts under it after cleanup - inspect before deleting anything" >&2
  fi
}

chroot_run() { sudo -n chroot "$M" bash -c "$1"; }

# ============================================================================
# Payload: priority order per the task spec. Each function is best-effort
# internally (log OK/FAILED per item) so one bad package name doesn't sink
# the whole build; the caller should still treat a FAILED on anything in
# the "must-have" list as worth a second look.
# ============================================================================

payload_dev_and_cli() {
  log "=== payload: dev toolchain + CLI kit + db clients + containers + gh + mcli ==="
  chroot_run '
    set -uo pipefail; L='"$L"'; log(){ echo "[$(date -Is)] $*" | tee -a "$L"; }
    export DEBIAN_FRONTEND=noninteractive
    apt-get update >>"$L" 2>&1
    apt-get install -y --no-install-recommends \
      git build-essential curl wget gnupg ca-certificates apt-transport-https software-properties-common \
      python3-venv python3-pip \
      jq yq ripgrep fd-find fzf bat tree mc httpie ncdu unzip vim btop tmux \
      nmap tcpdump mtr-tiny openssh-client rsync pciutils usbutils \
      postgresql-client mariadb-client redis-tools sqlite3 \
      docker.io docker-compose-v2 \
      smartmontools nvme-cli testdisk gddrescue gparted parted lvm2 mdadm cryptsetup \
      ntfs-3g exfatprogs btrfs-progs xfsprogs hdparm lshw strace \
      >>"$L" 2>&1
    apt-get install -y tldr >>"$L" 2>&1 || python3 -m pip install --break-system-packages tldr >>"$L" 2>&1 || log "WARN: tldr"
    ln -sf /usr/bin/fdfind /usr/local/bin/fd
    ln -sf /usr/bin/batcat /usr/local/bin/bat

    # nodejs: the Ubuntu noble apt package (18.19.1) is too old for the pi
    # CLI (needs node:module enableCompileCache, Node >=20.1) - go straight
    # to NodeSource 22.x LTS instead of apt nodejs/npm.
    install -d -m0755 /usr/share/keyrings
    curl -fsSL https://deb.nodesource.com/setup_22.x -o /tmp/nodesource_setup.sh >>"$L" 2>&1 \
      && bash /tmp/nodesource_setup.sh >>"$L" 2>&1 && apt-get install -y nodejs >>"$L" 2>&1 \
      && log "OK: nodejs $(node --version)" || log "FAILED: nodejs (NodeSource)"

    ( add-apt-repository -y ppa:apptainer/ppa && apt-get update && apt-get install -y apptainer ) >>"$L" 2>&1 \
      || { U=$(curl -fsSL https://api.github.com/repos/apptainer/apptainer/releases/latest | grep -oE "https://[^\" ]+_amd64\.deb" | grep -v suid | head -1); curl -fsSL -o /tmp/apptainer.deb "$U" && apt-get install -y /tmp/apptainer.deb; } >>"$L" 2>&1
    command -v apptainer >/dev/null && log "OK: apptainer" || log "FAILED: apptainer"

    install -d -m0755 /etc/apt/keyrings
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg >>"$L" 2>&1
    chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" > /etc/apt/sources.list.d/github-cli.list
    apt-get update >>"$L" 2>&1 && apt-get install -y gh >>"$L" 2>&1 && log "OK: gh" || log "FAILED: gh"

    # dl.min.io/client/* returns HTTP 410 (MinIO retired the public mc
    # download in 2026, folded into their closed-source AIStor product);
    # the still-live path is dl.min.io/aistor/mc/release/linux-amd64/mc.
    curl -fsSL -o /usr/local/bin/mcli https://dl.min.io/aistor/mc/release/linux-amd64/mc >>"$L" 2>&1 \
      && chmod 0755 /usr/local/bin/mcli && log "OK: mcli" || log "FAILED: mcli"

    ( curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip -o /tmp/awscliv2.zip \
      && cd /tmp && unzip -q -o awscliv2.zip && ./aws/install --update && rm -rf /tmp/aws /tmp/awscliv2.zip ) >>"$L" 2>&1 \
      && log "OK: aws-cli v2" || log "FAILED: aws-cli"

    ( install -d -m0755 /usr/share/keyrings; curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg \
      && echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" > /etc/apt/sources.list.d/google-chrome.list \
      && apt-get update && apt-get install -y google-chrome-stable ) >>"$L" 2>&1 && log "OK: chrome" || log "FAILED: chrome"
    ls /var/lib/snapd/seed/snaps 2>/dev/null | grep -qi firefox && log "OK: firefox snap already seeded on the ISO" || log "NOTE: firefox snap not found in seed"

    if [ ! -x /usr/local/go/bin/go ]; then
      V=$(curl -fsSL "https://go.dev/VERSION?m=text" | head -1)
      curl -fsSL "https://go.dev/dl/$V.linux-amd64.tar.gz" | tar -C /usr/local -xz >>"$L" 2>&1
      ln -sf /usr/local/go/bin/go /usr/local/bin/go; ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt
      log "OK: go $V"
    fi

    install -d -m0755 /opt/rust
    export RUSTUP_HOME=/opt/rust/rustup CARGO_HOME=/opt/rust/cargo
    if [ ! -x /opt/rust/cargo/bin/cargo ]; then
      curl -fsSL https://sh.rustup.rs -o /tmp/rustup-init.sh >>"$L" 2>&1
      sh /tmp/rustup-init.sh -y --no-modify-path --profile minimal >>"$L" 2>&1
      log "OK: rust (system-wide /opt/rust)"
    fi
    chmod -R a+rX /opt/rust
    for b in /opt/rust/cargo/bin/*; do ln -sf "$b" "/usr/local/bin/$(basename "$b")"; done
    printf "export RUSTUP_HOME=/opt/rust/rustup\nexport CARGO_HOME=/opt/rust/cargo\nexport PATH=\$CARGO_HOME/bin:\$PATH\n" > /etc/profile.d/zz-fiehnlab-rust.sh

    if [ ! -x /usr/local/bin/uv ]; then
      curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_UNMANAGED_INSTALL=1 sh >>"$L" 2>&1 && log "OK: uv"
    fi
  '
}

payload_ai_agents() {
  log "=== payload: AI agents (pi/herdr/claude/codex) + pi config in /etc/skel ==="
  chroot_run '
    set -uo pipefail; L='"$L"'; log(){ echo "[$(date -Is)] $*" | tee -a "$L"; }
    echo "prefix=/usr/local" > /etc/npmrc
    npm install -g @earendil-works/pi-coding-agent @openai/codex >>"$L" 2>&1 \
      && log "OK: pi + codex (npm global, system-wide, against the NodeSource runtime)" || log "FAILED: pi/codex npm install"

    if [ ! -x /usr/local/bin/claude ]; then
      install -d -m0755 /tmp/claude-install-home
      env HOME=/tmp/claude-install-home CLAUDE_INSTALL_ALLOW_SUDO=1 bash -c "curl -fsSL https://claude.ai/install.sh | bash" >>"$L" 2>&1
      [ -e /tmp/claude-install-home/.local/bin/claude ] \
        && cp -L /tmp/claude-install-home/.local/bin/claude /usr/local/bin/claude && chmod 0755 /usr/local/bin/claude \
        && log "OK: claude (relocated system-wide; needs CLAUDE_INSTALL_ALLOW_SUDO=1 under a root chroot)" \
        || log "FAILED: claude"
      rm -rf /tmp/claude-install-home
    fi

    if [ ! -x /usr/local/bin/herdr ]; then
      install -d -m0755 /tmp/herdr-install-home
      env HOME=/tmp/herdr-install-home bash -c "curl -fsSL https://herdr.dev/install.sh | sh" >>"$L" 2>&1
      HBIN=$(find /tmp/herdr-install-home -maxdepth 6 -type f -name herdr 2>/dev/null | head -1)
      [ -n "$HBIN" ] && cp "$HBIN" /usr/local/bin/herdr && chmod 0755 /usr/local/bin/herdr && log "OK: herdr" || log "FAILED: herdr"
      rm -rf /tmp/herdr-install-home
    fi

    # pi config: the live user (casper creates it from /etc/skel at boot -
    # it does not exist yet at build time) gets the exact toolset/config
    # from provision/autoinstall/desktop.user-data.tmpl, plus a local
    # "ollama" provider entry pi can be pointed at manually if
    # llm.metabolomics.us is unreachable (pi has no automatic failover).
    install -d -m0755 /etc/skel/.pi/agent /etc/skel/IdeaProjects
    printf "%s" "{\"defaultModel\":\"metabolomics/qwen3.8-flash-next\",\"defaultThinkingLevel\":\"low\",\"theme\":\"dark\",\"packages\":[\"../../IdeaProjects/pi-engineering-runtime\"],\"hideThinkingBlock\":false}" > /etc/skel/.pi/agent/settings.json
    printf "%s" "{\"providers\":{\"metabolomics\":{\"baseUrl\":\"https://llm.metabolomics.us/v1\",\"api\":\"openai-completions\",\"apiKey\":\"REPLACE_WITH_YOUR_KEY\",\"compat\":{\"supportsDeveloperRole\":false,\"supportsReasoningEffort\":true,\"max_tokens_field\":\"max_tokens\"},\"models\":[]},\"ollama\":{\"baseUrl\":\"http://localhost:11434/v1\",\"api\":\"openai-completions\",\"apiKey\":\"ollama\",\"compat\":{\"supportsDeveloperRole\":false,\"supportsReasoningEffort\":false,\"max_tokens_field\":\"max_tokens\"},\"models\":[]}}}" > /etc/skel/.pi/agent/models.json
    chmod 0644 /etc/skel/.pi/agent/*.json
    log "NOTE: pi-engineering itself (private repo) is cloned by fiehnlab-unlock after gh auth, not baked at build time."
  '
}

payload_unlock_and_readonly() {
  log "=== payload: fiehnlab-unlock + read-only mount discipline ==="
  chroot_run '
    set -uo pipefail; L='"$L"'; log(){ echo "[$(date -Is)] $*" | tee -a "$L"; }
    install -d -m0755 /usr/local/sbin /etc/skel/Desktop /usr/share/applications /etc/dconf/profile /etc/dconf/db/local.d
    [ -f /etc/dconf/profile/user ] || printf "user-db:user\nsystem-db:local\n" > /etc/dconf/profile/user
    printf "[org/gnome/desktop/media-handling]\nautomount=false\nautomount-open=false\n" > /etc/dconf/db/local.d/00-fiehnlab-no-automount
    dconf update >>"$L" 2>&1 && log "OK: dconf no-automount" || log "WARN: dconf update failed"
    cat > /usr/local/bin/mount-rw <<EOF
#!/usr/bin/env bash
set -euo pipefail
[ \$# -ge 1 ] || { echo "usage: mount-rw <device> [mountpoint]" >&2; exit 1; }
DEV="\$1"; MP="\${2:-/mnt/\$(basename "\$DEV")}"
sudo mkdir -p "\$MP"; sudo mount -o rw "\$DEV" "\$MP"
echo "mounted \$DEV at \$MP (read-write)"
EOF
    chmod 0755 /usr/local/bin/mount-rw
    if [ -f /etc/mdadm/mdadm.conf ]; then grep -q "^AUTO -all" /etc/mdadm/mdadm.conf || echo "AUTO -all" >> /etc/mdadm/mdadm.conf; fi
    log "OK: mount-rw + no-automount + mdadm AUTO -all"
  '
  # fiehnlab-unlock is long; write it from the host side for readability,
  # then copy in. See provision/live-rescue/files/fiehnlab-unlock.
  sudo -n install -m0755 "$(dirname "$0")/files/fiehnlab-unlock" "$M/usr/local/sbin/fiehnlab-unlock"
  sudo -n ln -sf /usr/local/sbin/fiehnlab-unlock "$M/usr/local/bin/fiehnlab-unlock"
  sudo -n install -m0644 "$(dirname "$0")/files/fiehnlab-unlock.desktop" "$M/usr/share/applications/fiehnlab-unlock.desktop"
  sudo -n cp "$(dirname "$0")/files/fiehnlab-unlock.desktop" "$M/etc/skel/Desktop/fiehnlab-unlock.desktop"
  sudo -n chmod 0755 "$M/etc/skel/Desktop/fiehnlab-unlock.desktop"
}

payload_gpu_helper() {
  log "=== payload: GPU repos staged (NO driver installed) + fiehnlab-gpu on-demand helper ==="
  # CRITICAL: this is a portable rescue stick for UNKNOWN target hardware.
  # Never apt-get install cuda-drivers/nvidia-driver/nvidia-dkms/amdgpu at
  # build time - it's +3-4GB, locked to the live kernel, and useless on
  # AMD or non-GPU targets. Only the apt repos + a helper that installs on
  # the ACTUAL target's hardware, on demand, get baked in.
  chroot_run '
    set -uo pipefail; L='"$L"'; log(){ echo "[$(date -Is)] $*" | tee -a "$L"; }
    ( install -d -m0755 /usr/share/keyrings
      D=$(. /etc/os-release; echo ${VERSION_ID//./})
      curl -fsSL "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu${D}/x86_64/cuda-keyring_1.1-1_all.deb" -o /tmp/cuda-keyring.deb \
      && dpkg -i /tmp/cuda-keyring.deb \
      && curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg \
      && curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | sed "s#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g" > /etc/apt/sources.list.d/nvidia-container-toolkit.list \
      && apt-get update ) >>"$L" 2>&1 && log "OK: cuda + nvidia-container-toolkit apt repos staged" || log "FAILED: cuda repo staging"
  '
  sudo -n install -m0755 "$(dirname "$0")/files/fiehnlab-gpu" "$M/usr/local/sbin/fiehnlab-gpu"
  sudo -n ln -sf /usr/local/sbin/fiehnlab-gpu "$M/usr/local/bin/fiehnlab-gpu"
}

payload_rescue_toolset() {
  $SKIP_RESCUE_TOOLS && { log "skipping curated rescue toolset (--skip-rescue-tools)"; return; }
  log "=== payload: curated diagnostic/rescue/forensic toolset ==="
  chroot_run '
    set -uo pipefail; L='"$L"'; log(){ echo "[$(date -Is)] $*" | tee -a "$L"; }
    export DEBIAN_FRONTEND=noninteractive
    echo "wireshark-common wireshark-common/install-setuid boolean false" | debconf-set-selections
    apt-get update >>"$L" 2>&1
    for p in inxi lynis ansible lm-sensors dmidecode nvme-cli edac-utils stress-ng fio memtester \
             nvtop radeontop glances tshark iperf3 ethtool dnsutils arp-scan iftop nethogs \
             snmp snmp-mibs-downloader wavemon partclone chntpw rclone restic borgbackup nwipe \
             sleuthkit rkhunter chkrootkit clamav binwalk neovim hwinfo gdisk; do
      apt-get install -y --no-install-recommends "$p" >>"$L" 2>&1 && log "OK: $p" || log "FAILED: $p"
    done
    ( cd /usr/local/bin && curl -fsSL https://getmic.ro | bash ) >>"$L" 2>&1 && chmod 0755 /usr/local/bin/micro && log "OK: micro" || log "FAILED: micro"
    ( AREL=$(curl -fsSL https://api.github.com/repos/FiloSottile/age/releases/latest | grep -oE "\"tag_name\": *\"[^\"]+\"" | cut -d\" -f4)
      curl -fsSL -o /tmp/age.tar.gz "https://github.com/FiloSottile/age/releases/download/${AREL}/age-${AREL}-linux-amd64.tar.gz" \
      && tar -C /tmp -xzf /tmp/age.tar.gz && install -m0755 /tmp/age/age /tmp/age/age-keygen /usr/local/bin/ && rm -rf /tmp/age /tmp/age.tar.gz ) >>"$L" 2>&1 \
      && log "OK: age" || log "FAILED: age"
    ( SREL=$(curl -fsSL https://api.github.com/repos/getsops/sops/releases/latest | grep -oE "\"tag_name\": *\"[^\"]+\"" | cut -d\" -f4)
      curl -fsSL -o /usr/local/bin/sops "https://github.com/getsops/sops/releases/download/${SREL}/sops-${SREL}.linux.amd64" && chmod 0755 /usr/local/bin/sops ) >>"$L" 2>&1 \
      && log "OK: sops" || log "FAILED: sops"
    ( python3 -m venv /opt/volatility3-venv && /opt/volatility3-venv/bin/pip install --no-cache-dir --upgrade pip >/dev/null \
      && /opt/volatility3-venv/bin/pip install --no-cache-dir volatility3 && ln -sf /opt/volatility3-venv/bin/vol /usr/local/bin/vol ) >>"$L" 2>&1 \
      && log "OK: volatility3 (vol)" || log "FAILED: volatility3"
    ( add-apt-repository -y ppa:yannubuntu/boot-repair && apt-get update && apt-get install -y boot-repair ) >>"$L" 2>&1 \
      && log "OK: boot-repair" || log "SKIP: boot-repair (PPA unavailable for this release)"
    apt-get install -y clonezilla >>"$L" 2>&1 && log "OK: clonezilla" || log "SKIP: clonezilla (not in repos; partclone covers imaging)"
  '
}

payload_ollama() {
  log "=== payload: ollama runtime + fiehnlab-pull-model (model NOT baked by default) ==="
  chroot_run '
    set -uo pipefail; L='"$L"'; log(){ echo "[$(date -Is)] $*" | tee -a "$L"; }
    curl -fsSL https://ollama.com/install.sh | sh >>"$L" 2>&1
    command -v ollama >/dev/null && log "OK: ollama $(ollama --version 2>&1 | head -1)" || log "FAILED: ollama"
  '
  sudo -n install -m0755 "$(dirname "$0")/files/fiehnlab-pull-model" "$M/usr/local/bin/fiehnlab-pull-model"
  if [ -n "$BAKE_MODEL" ]; then
    log "=== baking model '$BAKE_MODEL' into the image (this is the big/slow/deferrable step) ==="
    chroot_run "ollama serve >/tmp/ollama-serve.log 2>&1 & sleep 3; ollama pull '$BAKE_MODEL' && echo OK-MODEL-BAKED || echo FAILED-MODEL-BAKE; pkill ollama || true"
  else
    log "NOTE: no model baked (pass --bake-model NAME to change this). Ship fiehnlab-pull-model instead."
  fi
}

# Safety net: NEVER let a GPU driver survive into the squashfs. ollama's own
# install.sh (and anything else probing the BUILD HOST's /sys) can silently
# apt-get install the NVIDIA driver because it sees the build host's real
# GPU through the chroot. Run this unconditionally right before squashing.
purge_any_gpu_driver() {
  log "=== safety net: purge any GPU driver that snuck in (this is a portable image, driver is on-demand only) ==="
  chroot_run '
    set -uo pipefail; L='"$L"'
    export DEBIAN_FRONTEND=noninteractive
    if dpkg -l | grep -qiE "cuda-drivers|nvidia-driver"; then
      apt-get purge -y "cuda-drivers*" "*nvidia-driver*" "nvidia-dkms*" "libnvidia*" >>"$L" 2>&1
      apt-get purge -y --allow-change-held-packages "linux-generic-hwe-24.04" "linux-headers-generic-hwe-24.04" >>"$L" 2>&1 || true
      apt-get autoremove -y --purge >>"$L" 2>&1
      rm -rf /var/lib/dkms/*nvidia* /usr/src/nvidia-* /usr/src/linux-headers* /usr/src/linux-hwe* 2>/dev/null || true
    fi
    dpkg -l | grep -iE "cuda-drivers|nvidia-driver" && { echo "GPU DRIVER STILL PRESENT - BUILD SHOULD FAIL" >&2; exit 1; } || echo "confirmed: no GPU driver baked" | tee -a "$L"
  '
}

cleanup_chroot() {
  log "=== final cleanup (apt/pip/npm caches, logs) before resquash ==="
  chroot_run '
    apt-get clean; rm -rf /var/lib/apt/lists/*
    rm -rf /root/.cache /root/.npm /tmp/* 2>/dev/null
    find /var/log -type f -exec truncate -s0 {} \; 2>/dev/null
  '
}

# ============================================================================
# Repack: squashfs -> manifest/size -> md5sum.txt -> ISO
# ============================================================================

resquash_and_repack() {
  log "=== resquash the live layer (xz, 131072 block - matches the original) ==="
  sudo -n rm -f new.minimal.standard.live.squashfs
  sudo -n mksquashfs "$UPPER_MNT/upper" new.minimal.standard.live.squashfs -comp xz -b 131072 -no-recovery -noappend
  sudo -n chown "$(id -u)":"$(id -g)" new.minimal.standard.live.squashfs

  log "=== regenerate manifest (diff-style, matches the original's own format) + .size (sum of Installed-Size) ==="
  grep -E '^\+[^+]' minimal.manifest.orig | sed 's/^+//' > minimal-plus-only.txt
  grep -E '^\+[^+]' minimal.standard.manifest.orig | sed 's/^+//' > standard-plus-only.txt
  cat minimal-plus-only.txt standard-plus-only.txt | sort -u > standard-baseline-pkglist.txt
  sudo -n dpkg-query --admindir="$UPPER_MNT/upper/var/lib/dpkg" -W -f '${Package}\t${Version}\n' 2>/dev/null | sort > new-full-pkglist.txt
  comm -13 standard-baseline-pkglist.txt new-full-pkglist.txt | sed 's/^/+/' > new-plus-lines.txt
  { echo "--- /build/livecd.ubuntu.minimal.standard.manifest.full"; echo "+++ /build/livecd.ubuntu.minimal.standard.live.manifest.full"; cat new-plus-lines.txt; } > new.minimal.standard.live.manifest
  TOTKB=$(sudo -n dpkg-query --admindir="$UPPER_MNT/upper/var/lib/dpkg" -W -f '${Installed-Size}\n' 2>/dev/null | awk '{s+=$1} END{print s}')
  printf '%s' $(( TOTKB * 1024 )) > new.minimal.standard.live.size

  log "=== regenerate md5sum.txt for the 3 changed files ==="
  H_SQ=$(md5sum new.minimal.standard.live.squashfs | awk '{print $1}')
  H_MF=$(md5sum new.minimal.standard.live.manifest | awk '{print $1}')
  H_SZ=$(md5sum new.minimal.standard.live.size | awk '{print $1}')
  cp md5sum.txt.orig new.md5sum.txt; chmod u+w new.md5sum.txt
  sed -i "s#^[0-9a-f]\{32\}  \./casper/minimal\.standard\.live\.squashfs\$#${H_SQ}  ./casper/minimal.standard.live.squashfs#" new.md5sum.txt
  sed -i "s#^[0-9a-f]\{32\}  \./casper/minimal\.standard\.live\.manifest\$#${H_MF}  ./casper/minimal.standard.live.manifest#" new.md5sum.txt
  sed -i "s#^[0-9a-f]\{32\}  \./casper/minimal\.standard\.live\.size\$#${H_SZ}  ./casper/minimal.standard.live.size#" new.md5sum.txt

  log "=== xorriso replay: rebuild the hybrid BIOS+UEFI ISO ==="
  rm -f "$OUT_ISO"
  xorriso -indev "$BASE_ISO" -outdev "$OUT_ISO" \
    -boot_image any replay \
    -map new.minimal.standard.live.squashfs /casper/minimal.standard.live.squashfs \
    -map new.minimal.standard.live.manifest /casper/minimal.standard.live.manifest \
    -map new.minimal.standard.live.size /casper/minimal.standard.live.size \
    -map new.md5sum.txt /md5sum.txt
  log "ISO: $OUT_ISO ($(du -h "$OUT_ISO" | cut -f1))"
}

verify_offline() {
  log "=== offline verify: loop-mount + md5sum -c ==="
  MNT="$WORK/mnt/iso-verify"; mkdir -p "$MNT"
  sudo -n mount -o loop,ro "$OUT_ISO" "$MNT"
  BAD=$(cd "$MNT" && sudo -n md5sum -c md5sum.txt 2>/dev/null | grep -v ': OK' || true)
  sudo -n umount "$MNT"
  if [ -n "$BAD" ]; then echo "$BAD" >&2; echo "ERROR: md5sum mismatches in the rebuilt ISO" >&2; exit 1; fi
  log "OK: md5sum -c clean"
}

# ============================================================================
# Main
# ============================================================================

extract_layers
setup_overlay
chroot_enter

if $PHASE0_ONLY; then
  log "=== Phase 0: installing $PHASE0_PKG as the walking-skeleton proof ==="
  chroot_run "apt-get update >>$L 2>&1 && apt-get install -y --no-install-recommends $PHASE0_PKG >>$L 2>&1"
else
  payload_dev_and_cli
  payload_ai_agents
  payload_unlock_and_readonly
  payload_gpu_helper
  payload_rescue_toolset
  payload_ollama
fi

purge_any_gpu_driver
cleanup_chroot
chroot_exit
resquash_and_repack
verify_offline

log "DONE. Boot-verify manually in QEMU (OVMF, headless VNC+serial) before trusting this image -"
log "  see README.md 'QEMU verification' for the launch command and spot-check list."
