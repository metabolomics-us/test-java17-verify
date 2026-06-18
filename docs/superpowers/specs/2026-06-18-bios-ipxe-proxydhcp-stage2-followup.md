# Follow-up: BIOS iPXE won't fetch the HTTP stage-2 under proxyDHCP

**Status:** OPEN. Discovered while live-verifying `fix/proxydhcp-gpxe-chainload` on node-8 (2026-06-18).

## Context

The proxyDHCP **gPXE→iPXE chainload routing fix** (this branch) is implemented, deployed,
and live-verified on node-8: gPXE is now tagged separately (`dhcp-userclass=set:gpxe,gPXE`),
served `undionly.kpxe` over TFTP, and the resulting real iPXE is correctly excluded from the
gpxe tag and offered the HTTP stage-2 URL. That part works.

This follow-up tracks a **separate, newly-exposed blocker** that the original plan did not
anticipate: once real iPXE (the BIOS `undionly.kpxe` UNDI build) receives the stage-2 URL, it
does **not** complete the HTTP fetch from warewulfd.

## Evidence (node-8, MAC 28:92:4a:d1:e2:c0, head dnsmasq log 2026-06-18 09:07)

```
# Stage 1 — gPXE
1255269056 user class: gPXE
1255269056 tags: gpxe, ipxe, ens1f1
1255269056 PXE(ens1f1) 192.168.5.152 28:92:4a:d1:e2:c0 undionly.kpxe
dnsmasq-tftp: sent /var/lib/tftpboot/undionly.kpxe to 192.168.5.152      # ✓ chainload

# Stage 2 — real iPXE (different XID), correctly NOT tagged gpxe
205408347 vendor class: PXEClient
205408347 user class: iPXE
205408347 tags: ipxe, ens1f1
205408347 bootfile name: http://192.168.5.31:9873/ipxe/${mac:hexhyp}      # ✓ offered
# ...then this exact exchange repeats ~6×/second and stops. No HTTP GET ever reaches
# warewulfd (journalctl -u warewulfd shows ZERO entries for node-8's MAC). node-8 then
# falls back to local disk and boots its OLD OS (cluster-key SSH to 192.168.5.27 is refused).
```

## Why this was never seen before

node-9 — the only previously-provisioned compute node — is a **UEFI** Supermicro that boots
`warewulf/ipxe-snponly-x86_64.efi` and provisions fine via the same `dhcp-boot` stage-2 line.
node-8 is the **first BIOS/gPXE node** to reach stage-2, exercising the `undionly.kpxe`
(UNDI-driver) iPXE path under proxyDHCP for the first time.

## Hypothesis / directions to investigate

1. **Stage-2 delivery mechanism for BIOS iPXE under proxyDHCP.** Delivering the boot URL via
   `dhcp-boot` (DHCP option 67 filename) may not get consumed/chained by BIOS iPXE in
   proxyDHCP mode the way it does for UEFI. Try giving the `tag:ipxe` (real iPXE) request its
   own `pxe-service` entry pointing at the HTTP URL, or hand iPXE an **embedded chain script**
   (`pxe-service`/`dhcp-boot` → a small `.ipxe` over TFTP that does `chain http://.../${mac:hexhyp}`).
2. **`undionly.kpxe` feature set.** Confirm the staged `undionly.kpxe` (from `ipxe-bootimgs`)
   actually has HTTP + the NC522SFP UNDI path working — capture iPXE's console error via the
   node-8 iLO remote console on the next boot.
3. **`${mac:hexhyp}` expansion.** Verify BIOS iPXE expands `${mac:hexhyp}` when the URL arrives
   as the option-67 filename (vs. only inside an iPXE script). If not, an explicit chain
   script removes the ambiguity.

## Verification when fixed

Re-cycle node-8 (operator-approved, iLO `192.168.40.27` user `diego`, `ipmitool` from the
workstation). Expect warewulfd to log node-8 fetching the iPXE script + kernel + image, then
node-8 reaches Slurm `State=IDLE` on the WW image (cluster-key SSH to 192.168.5.27 works,
`slurmd active`, `/localscratch` ext4). **This wipes node-8's old OS — get per-node approval.**

## Related
- Branch/PR: `fix/proxydhcp-gpxe-chainload` (the routing fix this follows up).
- Spec: `docs/superpowers/specs/2026-06-18-proxydhcp-gpxe-chainload-design.md`
- Plan: `docs/superpowers/plans/2026-06-18-proxydhcp-gpxe-chainload.md`
