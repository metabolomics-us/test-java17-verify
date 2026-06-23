# Warewulf site overlays

Site overlays live in `/srv/warewulf/overlays` on the head, which Warewulf 4.7
searches **before** the stock `/usr/share/warewulf/overlays`. A site overlay with the
same name as a stock one **shadows it entirely**, so it must carry the overlay's full
file set, not just the changed file.

## NetworkManager — DHCP for compute `.5` addresses

`NetworkManager/` is the stock WW NetworkManager overlay with one change in
`rootfs/etc/NetworkManager/system-connections/ww4-managed.ww`: the `[ipv4]` block honors
a per-netdev **`dhcp` tag**:

```jinja
{{- if $netdev.Tags.dhcp }}
method=auto
{{- else if ... }}        # stock manual/disabled logic
```

When a node's primary netdev has `Tags[dhcp]=true`, its NIC keyfile renders
`ipv4 method=auto` (DHCP) instead of a static address — and the static `gateway=` line is
suppressed. The node's registered `Ipaddr` is **kept** (so the `host` overlay still writes
`/etc/hosts`); the cluster DHCP server (`192.168.5.1`) reserves that IP by MAC, so the node
still comes up on its assigned `.5` address. This is how every compute node was migrated
from static to DHCP (cluster-wide DHCP addressing, 2026-06).

### Deploy

`scripts/ww-register-nodes.sh` does this automatically: it tags each compute netdev
`dhcp=true` and copies this overlay into the site dir before `wwctl overlay build`.

Manual:

```bash
cp -aT provision/warewulf/overlays/NetworkManager /srv/warewulf/overlays/NetworkManager
wwctl node set <node> --netname default --nettagadd dhcp=true
wwctl overlay build
# verify the render:
wwctl overlay show NetworkManager /etc/NetworkManager/system-connections/ww4-managed.ww -r <node>
```

A node picks up the change on its next PXE reboot.
