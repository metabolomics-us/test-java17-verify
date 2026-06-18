# Design: BIOS-iPXE proxyDHCP stage-2 fix (staged A → B)

**Date:** 2026-06-18
**Status:** Approved (brainstorming) — ready for implementation plan.
**Supersedes the problem write-up in** `2026-06-18-bios-ipxe-proxydhcp-stage2-followup.md` (kept as the diagnosis record).

## Problem

After the gPXE→iPXE chainload routing fix (PR #23), legacy BIOS G7 nodes get as far as real
iPXE but never complete provisioning. Reproduced deterministically on node-8 (MAC
`28:92:4a:d1:e2:c0`, 2026-06-18 09:32):

- gPXE → `undionly.kpxe` over TFTP (stage-1) ✓
- real iPXE → offered `http://<head>:9873/ipxe/${mac:hexhyp}` via `dhcp-boot` → **~7 proxyDHCP
  retries in 4s, then gives up** → node-8 falls back to its old OS. **warewulfd never sees
  node-8's MAC** (no HTTP GET ever happens).

Serial-over-LAN capture yielded no iPXE console text (node-8 has no BIOS serial-console
redirection, and the stock `undionly.kpxe` is not built with a serial console), so the exact
iPXE error is unknown.

## Key facts that constrain the design

- The stage-2 server side (`dhcp-boot` → Warewulf iPXE HTTP script at `:9873/ipxe/<mac>`) is
  **proven working**: node-9 uses the *identical* `dhcp-boot` line and provisions fine.
- The **only** variable between working node-9 and failing node-8 is the iPXE binary:
  `ipxe-snponly-x86_64.efi` (UEFI, works) vs the stock 2020 EL9 `undionly.kpxe` (BIOS, loops).
- BIOS clients report DHCP client-arch `0` (`PXEClient:Arch:00000` in the logs); UEFI x64 is
  arch `7`/`9`.

## Approach: staged A → B

### Stage A — arch-scoped TFTP chain-script (cheap, reversible, also diagnostic)

Hand **BIOS** real-iPXE a tiny iPXE script **over TFTP** (which `undionly.kpxe` demonstrably
supports — it just loaded that way), and let the script do the HTTP chain explicitly. This
removes the two uncertain variables at once — delivery mechanism (TFTP filename is the reliable
BIOS-proxyDHCP path) and `${mac:hexhyp}` expansion (guaranteed inside a script) — and re-runs
`dhcp` so iPXE has an IP before the HTTP `chain`.

New TFTP script, templated by the head role — `warewulf-stage2.ipxe`:
```
#!ipxe
dhcp
chain http://{{ head_ip }}:9873/ipxe/${mac:hexhyp}
```
(`${mac:hexhyp}` is iPXE syntax and passes through Jinja untouched — Jinja uses `{{ }}`/`{% %}`,
not `${ }`.)

dnsmasq changes (`ansible/roles/head/templates/dnsmasq-proxy.conf.j2`), tagging BIOS by DHCP
client-arch 0 so node-9's proven UEFI path is untouched:
```
dhcp-match=set:bios,option:client-arch,0
...
# stage-2: BIOS real-iPXE → TFTP chain script;  UEFI real-iPXE → direct HTTP (unchanged, proven on node-9)
dhcp-boot=tag:ipxe,tag:!gpxe,tag:bios,warewulf-stage2.ipxe
dhcp-boot=tag:ipxe,tag:!gpxe,tag:!bios,http://{{ head_ip }}:9873/ipxe/${mac:hexhyp}
```
dnsmasq uses the first matching `dhcp-boot`; the BIOS line is ordered first. BIOS iPXE (tags
`ipxe,bios`) → `warewulf-stage2.ipxe`; UEFI iPXE (tags `ipxe`, not `bios`) → direct HTTP.

**Diagnostic value:** if BIOS iPXE *still* loops after this, the cause is narrowed to
`undionly.kpxe` lacking HTTP (or a NIC/UNDI limitation) → Stage B.

### Stage B — custom serial-enabled BIOS iPXE binary (fallback, only if A fails)

Build a custom `undionly.kpxe` from iPXE source with **HTTP** and a **serial console**
(`CONSOLE_SERIAL`) enabled — the serial console makes SOL a real diagnostic for node-8 and every
future G7 node. Build on the workstation (has internet egress; the head's egress is broken).
Commit the resulting binary into the repo and add a head-role task to install it into
`/var/lib/tftpboot/undionly.kpxe`, overriding the stock `ipxe-bootimgs` copy that the existing
`Stage iPXE bootloader` task installs.

Decision (approved): **build custom serial-enabled iPXE** if Stage B is reached (not the
prebuilt ipxe.org binary).

## Verification (both stages)

1. Deploy via the same targeted play used for PR #23 (head's `site.yml` aborts at the
   pre-existing BeeGFS-repo egress failure before the head play; deploy only the proxy/tftp
   tasks). `dnsmasq --test`; restart dnsmasq.
2. Power-cycle node-8 from the workstation (`ipmitool -H 192.168.40.27 -U diego`, password
   supplied per-session, never stored), with SOL capturing.
3. **Pass =** warewulfd logs node-8's MAC fetching `ipxe`/`kernel`/`image`, then node-8 reaches
   Slurm `State=IDLE` on the WW image: cluster-key SSH to `192.168.5.27` works, `slurmd active`,
   `/localscratch` mounted ext4. **This wipes node-8's old OS — already approved.**

## Scope / non-goals

- All persisted changes land under `ansible/roles/head/` (dnsmasq template + new TFTP-script
  template; for Stage B, the iPXE binary + an install task) and deploy declaratively.
- No change to the working gPXE→undionly routing (PR #23) or the UEFI/node-9 path.
- Other G7 nodes still boot disk-first until their RBSU is set to PXE; this design only makes the
  BIOS stage-2 path work when they are.

## Testing notes

This repo has no dnsmasq/iPXE unit-test harness; verification is grep-gated offline checks
(`dnsmasq --test`, presence of directives/script) plus the live node-8 boot. Stage A is
validated entirely by the live boot (warewulfd serving + node IDLE). Stage B adds the binary
build/install, validated the same way (and now with serial-console visibility on SOL).

## Resolution (2026-06-18) — root cause + Approach C

Stages A and B as designed **both failed at the same point**, which pinpointed the real cause:

- **Stage A** (BIOS stage-2 via `dhcp-boot` → `warewulf-stage2.ipxe` over TFTP): node-8's real
  iPXE was correctly offered the script (`bootfile name: warewulf-stage2.ipxe`, `tags: ipxe,
  bios`) but **never downloaded it** — same loop as the original HTTP attempt.
- **Stage B** (current iPXE build with HTTP + `CONSOLE_SERIAL`): **identical** behaviour →
  proved it is *not* a binary-age / HTTP-support problem. The serial console also did **not**
  reach the iLO SOL (COM mismatch: iPXE COM1 vs HP G7 iLO virtual serial port = COM2), so SOL
  gave no iPXE output.
- **Root cause (from the dnsmasq option dump):** the proxyDHCP `dhcp-boot` reply to BIOS iPXE
  carried option 54 (server-identifier) but **no `next server` / siaddr**. BIOS iPXE thus had a
  bootfile *name* with no TFTP server to fetch it from, so it re-issued the PXE request ~7×/sec
  and fell back to disk. The working stage-1 reply (via `pxe-service`) *did* include
  `next server: 192.168.5.31`.

**Approach C (the actual fix, implemented):** deliver the BIOS stage-2 via **`pxe-service`**,
not `dhcp-boot` — `pxe-service` populates next-server (as it does for stage-1):
```
pxe-service=tag:ipxe,tag:!gpxe,x86PC,"Warewulf iPXE (BIOS stage-2)",warewulf-stage2.ipxe
```
The `warewulf-stage2.ipxe` script (Stage A) and the `bios` client-arch tag are retained — the
script is now delivered via pxe-service, and `tag:!bios` still keeps BIOS off the UEFI HTTP
`dhcp-boot`. UEFI/node-9 is unchanged.

**Verified end-to-end on node-8 (2026-06-18):** `sent .../undionly.kpxe` → `sent
.../warewulf-stage2.ipxe` (first time it ever downloaded the script) → warewulfd served
`ipxe`/`kernel`/`image`/`system`/`runtime` → node-8 booted the WW image (cluster-key SSH,
kernel 5.14.0-687.15.1.el9_8, `/localscratch` = `/dev/nvme0n1p2` ext4) → Slurm `State=IDLE`,
`idle` in `compute`/`mpi`. node-8's old OS is now wiped (intended).

**Custom-binary note:** because the fix is delivery-side (pxe-service supplies next-server
regardless of the iPXE binary), the custom serial+HTTP `undionly.kpxe` is likely **not strictly
required** — the stock binary would probably work too. It is kept as a defensive upgrade
(current iPXE; latent serial console once COM-aligned to COM2). A future cleanup could confirm
the stock binary works and drop the vendored blob.
