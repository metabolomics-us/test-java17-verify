# Design: PXE-served unattended kickstart installer for stateful nodes

**Date:** 2026-06-18
**Status:** Approved (brainstorming) — ready for implementation plan.
**Supersedes:** Stage 1 ("Install Rocky 9 ... via BMC virtual media") of
`docs/superpowers/specs/2026-06-18-beegfs-storage-tier-design.md`. Stages 0, 2, 3, 4 of that
spec are unchanged.

## Problem

Stateful-node OS installs (storage nodes now; head excepted) require manual BMC virtual-media
boot + typing `inst.ks=` at the installer prompt — the one un-automated step in cluster
bring-up. We want the storage nodes (`kvm-node-10`/`11`) installed **fully remotely** (no
virtual media, no console typing), and the mechanism to be a **reusable, loop-safe capability**
for any future stateful node — the first building block of full cluster-init automation.

## Approach

Reuse the existing iPXE infrastructure (the head's dnsmasq proxyDHCP already chainloads BIOS
clients gPXE → `undionly.kpxe` → real iPXE → a MAC/arch-gated boot file). Add a **MAC-gated
branch** that hands the storage nodes an iPXE script which boots the **Rocky 9 netboot
installer** with their per-node kickstart, instead of the Warewulf compute path. Trigger each
install with a **one-time** `ipmitool chassis bootdev pxe` + power-cycle, so a node installs
once and then boots from disk — no reinstall loop.

## Components (all additive to the `head` role + a render tweak)

### 1. Rocky 9 installer assets on the head
A head-role task fetches the Rocky 9 netboot installer kernel + initrd from
`https://dl.rockylinux.org/pub/rocky/9/BaseOS/x86_64/os/images/pxeboot/{vmlinuz,initrd.img}`
(the head has campus egress) into `/srv/provision/rocky9/`. Idempotent (`creates:`/checksum).

### 2. Durable install-assets HTTP service
Replace the ad-hoc transient `ks-http` server with a head-role-managed systemd unit
(`install-assets-http.service`, templated) running `python3 -m http.server 8000 --bind {{ head_ip }}`
rooted at **`/srv/provision/`**. Layout:
- `/srv/provision/rocky9/{vmlinuz,initrd.img}` — installer images (component 1)
- `/srv/provision/ks/<mac:hexhyp>.ks` — rendered per-node kickstarts (component 4)

Enabled + started; survives reboot. (ens1f1/cluster is in firewalld's `trusted` zone, so
`:8000` is reachable from the `.5` fabric — already verified.)

### 3. MAC-gated iPXE installer (the core)
In `ansible/roles/head/templates/dnsmasq-proxy.conf.j2`:
- Tag the stateful-install MACs: one `dhcp-mac=set:ksinstall,{{ mac }}` line per storage node
  (rendered from the `[storage]` inventory `storage_10g_mac` vars).
- Add, **before** the existing `warewulf-stage2.ipxe` line:
  `pxe-service=tag:ipxe,tag:!gpxe,tag:ksinstall,x86PC,"Rocky 9 installer",rocky-install.ipxe`
- Change the existing stage-2 line to exclude it: `pxe-service=tag:ipxe,tag:!gpxe,tag:!ksinstall,x86PC,...,warewulf-stage2.ipxe`
  (mutually-exclusive `ksinstall`/`!ksinstall`, same idiom as `bios`/`!bios`).

New TFTP-served iPXE script `ansible/roles/head/templates/rocky-install.ipxe.j2` → staged to
`/var/lib/tftpboot/rocky-install.ipxe`:
```
#!ipxe
# {{ ansible_managed }}
# Stateful-node Rocky 9 unattended installer. Reached only by MACs tagged ksinstall
# (see dnsmasq-proxy.conf). Per-node kickstart resolved by the booting NIC's MAC.
echo Booting Rocky 9 installer for ${net0/mac} ...
kernel http://{{ head_ip }}:8000/rocky9/vmlinuz inst.ks=http://{{ head_ip }}:8000/ks/${mac:hexhyp}.ks ip=dhcp inst.text
initrd http://{{ head_ip }}:8000/rocky9/initrd.img
boot
```

### 4. Kickstarts keyed by MAC
The head role renders the existing `provision/kickstart/storage-node.ks.j2` once per
`[storage]` host into **`/srv/provision/ks/{{ storage_10g_mac | replace(':','-') }}.ks`**
(hex-hyphen form matching iPXE's `${mac:hexhyp}`) — a loop over `groups['storage']` using each
host's vars. This is the single authoritative kickstart path for PXE; it supersedes the
standalone `render-kickstarts.yml` repo-dir output from the prior task (that play can be
removed or left unused). Kickstart content is unchanged (per-node, `%pre` MAC-guarded, OS on
`sda`, `nvme0n1` untouched). One iPXE script serves all stateful nodes via `${mac:hexhyp}`.

### 5. Install orchestration (operator + ipmitool, scriptable)
Per node, driven from the workstation/head via `ipmitool` (BMCs `192.168.40.29/.30`, G7 creds):
1. Confirm BIOS boot order is **disk-first** (so only an explicit override triggers PXE).
2. `ipmitool -H <bmc> chassis bootdev pxe` — **one-time** override (not `options=persistent`).
3. `ipmitool -H <bmc> chassis power reset`.
4. Flow: PXE → undionly.kpxe → iPXE → (`ksinstall` tag) → `rocky-install.ipxe` → Rocky
   installer → `inst.ks` → unattended install to `sda` → reboot → no override → boots disk.
   Watch SOL for progress.

**Loop safety:** the one-time `bootdev pxe` is consumed on the install boot; with disk-first
order the node boots its new OS afterward. The `ksinstall` MAC tag stays in the head config
(persistent capability) but only fires when a future boot is explicitly PXE-overridden.

## Verification (Stage 1 exit — replaces the manual version)

- Offline: `bash -n`/grep gates on the dnsmasq template (`ksinstall` tag + the two
  `pxe-service` lines), Jinja parse of `rocky-install.ipxe.j2`, `ksvalidator` on a MAC-named
  rendered kickstart, YAML on the head tasks + render play.
- Live: after deploy + one-time-PXE power-cycle, each storage node installs unattended and
  reboots; from the head, `ssh root@192.168.5.29/.30` succeeds with the cluster key,
  `cat /etc/rocky-release` shows Rocky 9, `lsblk` shows `sda` (OS) + `nvme0n1` (untouched).
- Then the storage-tier plan continues unchanged: Stage 2 (`site.yml --limit storage`) →
  Stage 3 (buddy mirror) → Stage 4 (enable clients + smoke test).

## Scope / non-goals

- This builds the **PXE-install capability** + uses it for node-10/11. It does **not** include
  the local repo mirror or the top-level cluster orchestrator (automation moves #2/#3) — noted
  follow-ons.
- The **head node itself** is out of scope (it is the PXE server; its OS remains a one-time
  bootstrap — the irreducible manual seed).
- No change to the compute Warewulf path, BeeGFS, or `/localscratch`.

## Risks

- The Rocky 9 netboot `vmlinuz`/`initrd.img` must match the install source in the kickstart
  (both Rocky 9 / 9.x current) — fetch both from the same `9/BaseOS/.../os/` tree.
- The storage nodes' BIOS boot order must be disk-first for loop safety; if it is PXE-first,
  remove the `ksinstall` tag after install (documented fallback).
- `inst.ks` + installer still need working DNS/egress on the `.5` fabric — already verified
  (`192.168.5.1` resolves; fabric routes to the internet).
