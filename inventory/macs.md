# Provisioning-NIC MAC Map (Warewulf PXE)

_Derived from `inventory/nodes.csv` by extract-macs.sh (provisioning subnet: `192.168.5.x`)_

PXE MAC is the **permanent (burned-in)** address where it differs from the runtime MAC — the BIOS PXE ROM presents the burned-in one, not the bond/bridge runtime MAC.

## Proposed Warewulf mapping

| Node | Prov NIC | PXE MAC | Speed | IPv4 (today) | Notes |
|------|----------|---------|-------|--------------|-------|
| kvm-node-1 | ens2f0 | `78:e3:b5:f5:27:f0` | 10000Mb | 192.168.5.20/24 |  |
| kvm-node-3 | ens2f0 | `78:e3:b5:f5:ec:a8` | 10000Mb | 192.168.5.22/24 |  |
| kvm-node-4 | ens2f0 | `78:e3:b5:f5:bc:20` | 10000Mb | 192.168.5.23/24 |  |
| kvm-node-5 | ens2f0 | `80:c1:6e:aa:12:e8` | 10000Mb | 192.168.5.24/24 |  |
| kvm-node-6 | ens2f0 | `78:e3:b5:f5:ec:e0` | 10000Mb | 192.168.5.25/24 |  |
| kvm-node-7 | — | — | — | — | unreachable — collect when node returns |
| kvm-node-8 | ens2f0 | `28:92:4a:d1:e2:c0` | 10000Mb | 192.168.5.27/24 |  |
| kvm-node-9 | enp7s0f0 | `00:25:90:4f:51:0c` | 1000Mb | — | no physical NIC holds 192.168.5.x (IP on bond0) — PXE NIC is a guess, confirm against BIOS PXE port |
| kvm-node-10 | eno2 | `0c:c4:7a:78:a0:03` | 100Mb | 192.168.5.29/24 | WARNING: 100Mb link on eno2 — check cable/switch port |
| kvm-node-11 | eno2 | `0c:c4:7a:7c:30:d5` | 1000Mb | 192.168.5.30/24 |  |
| kvm-node-12 | eno2 | `0c:c4:7a:6b:70:db` | 1000Mb | 192.168.5.31/24 |  |

## All physical NICs

| Node | NIC | PXE MAC (perm) | Runtime MAC | State | Speed | IPv4 |
|------|-----|----------------|-------------|-------|-------|------|
| kvm-node-1 | enp3s0f0 | `44:1e:a1:5a:08:d4` | `0e:a9:04:e8:64:b8` | up | 1000Mb | — |
| kvm-node-1 | enp3s0f1 | `44:1e:a1:5a:08:d6` | `0e:a9:04:e8:64:b8` | up | 1000Mb | — |
| kvm-node-1 | enp4s0f0 | `44:1e:a1:5a:18:04` | `0e:a9:04:e8:64:b8` | up | 1000Mb | — |
| kvm-node-1 | enp4s0f1 | `44:1e:a1:5a:18:06` | `0e:a9:04:e8:64:b8` | up | 1000Mb | — |
| kvm-node-1 ← | ens2f0 | `78:e3:b5:f5:27:f0` | `78:e3:b5:f5:27:f0` | up | 10000Mb | 192.168.5.20/24 |
| kvm-node-1 | ens2f1 | `78:e3:b5:f5:27:f4` | `78:e3:b5:f5:27:f4` | down | -1Mb | — |
| kvm-node-3 | enp3s0f0 | `3c:4a:92:eb:c9:b4` | `8e:d6:3e:cf:c7:c7` | up | 1000Mb | — |
| kvm-node-3 | enp3s0f1 | `3c:4a:92:eb:c9:b6` | `8e:d6:3e:cf:c7:c7` | up | 1000Mb | — |
| kvm-node-3 | enp4s0f0 | `3c:4a:92:eb:c9:ac` | `8e:d6:3e:cf:c7:c7` | up | 1000Mb | — |
| kvm-node-3 | enp4s0f1 | `3c:4a:92:eb:c9:ae` | `8e:d6:3e:cf:c7:c7` | up | 1000Mb | — |
| kvm-node-3 ← | ens2f0 | `78:e3:b5:f5:ec:a8` | `78:e3:b5:f5:ec:a8` | up | 10000Mb | 192.168.5.22/24 |
| kvm-node-3 | ens2f1 | `78:e3:b5:f5:ec:ac` | `78:e3:b5:f5:ec:ac` | down | -1Mb | — |
| kvm-node-4 | enp3s0f0 | `10:1f:74:2f:e0:54` | `e6:2d:0a:54:02:96` | up | 1000Mb | — |
| kvm-node-4 | enp3s0f1 | `10:1f:74:2f:e0:56` | `e6:2d:0a:54:02:96` | up | 1000Mb | — |
| kvm-node-4 | enp4s0f0 | `10:1f:74:2f:e0:4c` | `e6:2d:0a:54:02:96` | up | 1000Mb | — |
| kvm-node-4 | enp4s0f1 | `10:1f:74:2f:e0:4e` | `e6:2d:0a:54:02:96` | up | 1000Mb | — |
| kvm-node-4 ← | ens2f0 | `78:e3:b5:f5:bc:20` | `78:e3:b5:f5:bc:20` | up | 10000Mb | 192.168.5.23/24 |
| kvm-node-4 | ens2f1 | `78:e3:b5:f5:bc:24` | `78:e3:b5:f5:bc:24` | down | -1Mb | — |
| kvm-node-5 | enp3s0f0 | `44:1e:a1:47:b5:b4` | `12:9a:5f:4e:00:7b` | up | 1000Mb | — |
| kvm-node-5 | enp3s0f1 | `44:1e:a1:47:b5:b6` | `12:9a:5f:4e:00:7b` | up | 1000Mb | — |
| kvm-node-5 | enp4s0f0 | `44:1e:a1:47:b5:94` | `12:9a:5f:4e:00:7b` | up | 1000Mb | — |
| kvm-node-5 | enp4s0f1 | `44:1e:a1:47:b5:96` | `12:9a:5f:4e:00:7b` | up | 1000Mb | — |
| kvm-node-5 ← | ens2f0 | `80:c1:6e:aa:12:e8` | `80:c1:6e:aa:12:e8` | up | 10000Mb | 192.168.5.24/24 |
| kvm-node-5 | ens2f1 | `80:c1:6e:aa:12:ec` | `80:c1:6e:aa:12:ec` | down | -1Mb | — |
| kvm-node-6 | enp3s0f0 | `80:c1:6e:65:bd:d0` | `8e:2a:aa:bc:d8:77` | up | 1000Mb | — |
| kvm-node-6 | enp3s0f1 | `80:c1:6e:65:bd:d2` | `8e:2a:aa:bc:d8:77` | up | 1000Mb | — |
| kvm-node-6 | enp4s0f0 | `80:c1:6e:65:bd:44` | `8e:2a:aa:bc:d8:77` | up | 1000Mb | — |
| kvm-node-6 | enp4s0f1 | `80:c1:6e:65:bd:46` | `8e:2a:aa:bc:d8:77` | up | 1000Mb | — |
| kvm-node-6 ← | ens2f0 | `78:e3:b5:f5:ec:e0` | `78:e3:b5:f5:ec:e0` | up | 10000Mb | 192.168.5.25/24 |
| kvm-node-6 | ens2f1 | `78:e3:b5:f5:ec:e4` | `78:e3:b5:f5:ec:e4` | down | -1Mb | — |
| kvm-node-8 | enp3s0f0 | `44:1e:a1:4e:22:b8` | `ea:05:7f:21:f8:24` | up | 1000Mb | — |
| kvm-node-8 | enp3s0f1 | `44:1e:a1:4e:22:ba` | `ea:05:7f:21:f8:24` | up | 1000Mb | — |
| kvm-node-8 | enp4s0f0 | `44:1e:a1:4e:22:c8` | `ea:05:7f:21:f8:24` | up | 1000Mb | — |
| kvm-node-8 | enp4s0f1 | `44:1e:a1:4e:22:ca` | `ea:05:7f:21:f8:24` | up | 1000Mb | — |
| kvm-node-8 ← | ens2f0 | `28:92:4a:d1:e2:c0` | `28:92:4a:d1:e2:c0` | up | 10000Mb | 192.168.5.27/24 |
| kvm-node-8 | ens2f1 | `28:92:4a:d1:e2:c4` | `28:92:4a:d1:e2:c4` | down | -1Mb | — |
| kvm-node-9 | enp2s0 | `00:1b:21:bf:02:7c` | `00:1b:21:bf:02:7c` | down | -1Mb | — |
| kvm-node-9 ← | enp7s0f0 | `00:25:90:4f:51:0c` | `aa:04:45:88:8e:aa` | up | 1000Mb | — |
| kvm-node-9 | enp7s0f1 | `00:25:90:4f:51:0d` | `aa:04:45:88:8e:aa` | up | 1000Mb | — |
| kvm-node-9 | enp7s0f2 | `00:25:90:4f:51:0e` | `aa:04:45:88:8e:aa` | up | 1000Mb | — |
| kvm-node-9 | enp7s0f3 | `00:25:90:4f:51:0f` | `aa:04:45:88:8e:aa` | up | 1000Mb | — |
| kvm-node-10 | eno1 | `0c:c4:7a:78:a0:02` | `0c:c4:7a:78:a0:02` | down | -1Mb | — |
| kvm-node-10 ← | eno2 | `0c:c4:7a:78:a0:03` | `0c:c4:7a:78:a0:03` | up | 100Mb | 192.168.5.29/24 |
| kvm-node-10 | eno3 | `0c:c4:7a:78:a4:b6` | `0c:c4:7a:78:a4:b6` | down | -1Mb | — |
| kvm-node-10 | eno4 | `0c:c4:7a:78:a4:b7` | `0c:c4:7a:78:a4:b7` | down | -1Mb | — |
| kvm-node-11 | eno1 | `0c:c4:7a:7c:30:d4` | `0c:c4:7a:7c:30:d4` | down | -1Mb | — |
| kvm-node-11 ← | eno2 | `0c:c4:7a:7c:30:d5` | `0c:c4:7a:7c:30:d5` | up | 1000Mb | 192.168.5.30/24 |
| kvm-node-11 | eno3 | `0c:c4:7a:7c:35:5c` | `0c:c4:7a:7c:35:5c` | down | -1Mb | — |
| kvm-node-11 | eno4 | `0c:c4:7a:7c:35:5d` | `0c:c4:7a:7c:35:5d` | down | -1Mb | — |
| kvm-node-12 | eno1 | `0c:c4:7a:6b:70:da` | `0c:c4:7a:6b:70:da` | down | -1Mb | — |
| kvm-node-12 ← | eno2 | `0c:c4:7a:6b:70:db` | `0c:c4:7a:6b:70:db` | up | 1000Mb | 192.168.5.31/24 |
