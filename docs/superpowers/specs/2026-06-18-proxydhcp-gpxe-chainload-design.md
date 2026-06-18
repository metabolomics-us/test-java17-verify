# proxyDHCP gPXE→iPXE chainload fix — design

**Date:** 2026-06-18
**Status:** approved (brainstorming) → ready for implementation plan

## Problem

The G7 compute nodes (kvm-node-1,3,4,5,6,8) have an HP **NC522SFP 10GbE** card whose
network-boot oROM is legacy **gPXE** (iPXE's predecessor). When such a node is set to PXE
off the 10G NIC, it never finishes netbooting and falls back to its old on-disk OS.

Root-caused live on node-8 (2026-06-18): the head's proxyDHCP
(`/etc/dnsmasq.d/warewulf-proxy.conf`, from `dnsmasq-proxy.conf.j2`) classifies clients
with `dhcp-match=set:ipxe,175`. **gPXE also sets DHCP option 175**, so it is tagged `ipxe`
and sent straight to the stage-2 HTTP chain
(`dhcp-boot=tag:ipxe,http://<head>:9873/ipxe/${mac}`). Legacy gPXE cannot execute that
chain — `warewulfd` logs **zero** serve requests from the node — so it times out and boots
the disk. A true PXE ROM (no opt-175) instead gets `undionly.kpxe` over TFTP and chainloads
real iPXE, which then works.

Evidence (node-8, MAC `28:92:4a:d1:e2:c0`): dnsmasq logged
`PXE(ens1f1) … user class: gPXE`, an iPXE stage-2 DHCP (`client provides name: kvm-node-8`),
and **no** `warewulfd` SERV lines → chain never completed. node-8's gPXE oROM itself is
fine; the misclassification is the bug. This affects every G7 node (same card).

An orphaned `/var/lib/tftpboot/warewulf-chain.ipxe` (88 B) is the remnant of an earlier
"live fix" that was never persisted into Ansible and is not referenced by the live config.

## Decision

Distinguish legacy gPXE from real iPXE in the proxyDHCP config (Approach A) so gPXE takes
the **stage-1 chainload** path (gets `undionly.kpxe`, chainloads real iPXE, then proceeds to
the HTTP stage-2). Pure config change in the template we already own; fixes the whole G7
fleet; no NIC firmware flashing.

## Solution — `ansible/roles/head/templates/dnsmasq-proxy.conf.j2`

gPXE identifies itself with DHCP **user-class `gPXE`** (distinct from real iPXE's `iPXE`).
Add a tag for it and adjust the two boot stages:

1. Add the user-class match (near the existing `dhcp-match=set:ipxe,175`):
   ```
   # gPXE (legacy iPXE predecessor, e.g. the NC522SFP 10GbE oROM) ALSO sets opt 175, so it
   # is tagged ipxe above. Tag it separately by user-class so we DON'T send it to the HTTP
   # stage-2 (which it can't run) — instead it gets undionly.kpxe below and chainloads real iPXE.
   dhcp-match=set:gpxe,user-class,gPXE
   ```
2. Add a stage-1 BIOS service for gPXE (the existing `tag:!ipxe,x86PC` line skips gPXE
   because gPXE is tagged `ipxe`):
   ```
   pxe-service=tag:gpxe,x86PC,"Warewulf iPXE (gPXE->iPXE)",undionly.kpxe
   ```
3. Restrict the stage-2 HTTP chain to *real* iPXE (exclude gPXE):
   ```
   dhcp-boot=tag:ipxe,tag:!gpxe,http://{{ head_ip }}:9873/ipxe/${mac:hexhyp}
   ```

Resulting boot flow:
- **vanilla PXE ROM** (no opt-175, not gPXE): `tag:!ipxe` → `undionly.kpxe` → real iPXE →
  opt-175, user-class iPXE → `tag:ipxe,!gpxe` → HTTP. (unchanged)
- **gPXE** (opt-175 + user-class gPXE): tagged `ipxe` *and* `gpxe` → `pxe-service tag:gpxe`
  serves `undionly.kpxe`; the stage-2 `dhcp-boot` is excluded (`!gpxe`) → gPXE chainloads
  real iPXE → re-DHCPs as user-class iPXE (not gPXE) → `tag:ipxe,!gpxe` → HTTP → boots. (fixed)
- **real iPXE / UEFI**: never tagged `gpxe` → unchanged.

### Cleanup
Remove the orphaned `/var/lib/tftpboot/warewulf-chain.ipxe` and ensure the head role keeps
it absent (it is unused and misleading).

## Error handling / degradation
- A node whose RBSU is **not** set to PXE-first still boots its disk OS — this config change
  is non-destructive to nodes not explicitly set to network-boot. Only a node set to 10G PXE
  (currently just node-8) will provision.
- If a node sends neither opt-175 nor user-class gPXE (plain PXE ROM), it still gets the
  stage-1 `undionly.kpxe` path unchanged.

## Testing / verification
- **Render check (offline):** confirm the deployed `/etc/dnsmasq.d/warewulf-proxy.conf`
  contains `dhcp-match=set:gpxe,user-class,gPXE`, the `tag:gpxe … undionly.kpxe` pxe-service,
  and the stage-2 `dhcp-boot=tag:ipxe,tag:!gpxe,…`; and that `dnsmasq` reloads cleanly
  (`dnsmasq --test` / service active).
- **Live on node-8** (RBSU already 10G / IPL:1, Port 1): reload dnsmasq on the head, then
  PXE-boot node-8 and watch the head logs for the full chain —
  `gPXE → undionly.kpxe (TFTP) → real iPXE → http://<head>:9873/ipxe/<mac> (warewulfd SERV)`
  → node-8 boots the Warewulf image. Confirm node-8 comes up: `slurmd active`,
  `/localscratch` mounted, Slurm `State=IDLE`. **This provisions node-8 and wipes its old
  OS — intended.**

## Rollout note
With the proxy fixed, any G7 node can be provisioned by (a) setting its RBSU to PXE off the
10G NIC (IPL:1) — an interactive RBSU/console step per node — then (b) booting it (which
wipes its old OS). The proxy change alone wipes nothing.
