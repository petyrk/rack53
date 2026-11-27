# EVPN over Thunderbolt on Proxmox VE 9

<!--
VERIFY BEFORE PUBLISHING (HTML comments don't render on GitHub):
- Replace ARTICLE_URL with the Medium or Substack link
- configs/etc/pve/sdn/*.cfg are reconstructed from the GUI screenshots, except controllers.cfg. Replace them with `cat` output from a node.
- fabrics.cfg shows the Thunderbolt ports unnumbered, but protium's fabric routes use next hops 10.0.12.2 and 10.0.31.1, so the real file carries interface IPs. The link table says 10.0.13.0/30 for protium–tritium; the GUI shows 10.0.31.0/30.
- Confirm the Thunderbolt MTU is 9000 or more (`ip link show thunderbolt0`)
- The EVPN summary and VNI 100 outputs were captured before the isotope renumber, with IPs edited to match: re-capture them
-->

A three-node Proxmox VE 9 cluster with no switch in the VM data path. The nodes connect in a Thunderbolt ring, run OpenFabric (IS-IS) as the underlay, and peer iBGP EVPN between loopbacks. VMs sit on two VXLAN VNets with an anycast gateway on every node, and traffic between the VNets is routed with symmetric IRB. Protium and deuterium are exit nodes to the LAN, with protium as primary.

The background and design reasoning are in the article: [Proxmox SDN: VXLAN Networking on a 3 Nodes Clusters](ARTICLE_URL). This repo has the setup steps, the configs and the test results.

![fusion EVPN overview: protium, deuterium and tritium in a Thunderbolt ring with VMs as CEs, protium as primary exit to the LAN router](diagrams/fusion-evpn-overview.png)

## Contents

- [What you end up with](#what-you-end-up-with)
- [Hardware](#hardware)
- [Prerequisites](#prerequisites)
- [Repo layout](#repo-layout)
- [Step 1: Thunderbolt networking](#step-1-thunderbolt-networking)
- [Step 2: OpenFabric underlay](#step-2-openfabric-underlay)
- [Step 3: Measure the links](#step-3-measure-the-links)
- [Step 4: EVPN controller, zone and VNets](#step-4-evpn-controller-zone-and-vnets)
- [Step 5: Verify BGP EVPN](#step-5-verify-bgp-evpn)
- [Step 6: Test with VMs](#step-6-test-with-vms)
- [Results](#results)
- [References](#references)

## What you end up with

The nodes are named after the hydrogen isotopes, and the mass number is the node ID. Every address and identifier on a node is derived from it.

| Node | ID | Management (`vmbr0`) | Loopback, router ID, VTEP | OpenFabric NET |
|---|---|---|---|---|
| protium | 1 | 10.1.1.11/24 | 10.255.0.1/32 | 49.0001.0102.5500.0001.00 |
| deuterium | 2 | 10.1.1.12/24 | 10.255.0.2/32 | 49.0001.0102.5500.0002.00 |
| tritium | 3 | 10.1.1.13/24 | 10.255.0.3/32 | 49.0001.0102.5500.0003.00 |

| Thunderbolt link | Subnet |
|---|---|
| protium–deuterium | 10.0.12.0/30 |
| protium–tritium | 10.0.13.0/30 |
| deuterium–tritium | 10.0.23.0/30 |

| Object | Name | VNI | Prefix | Gateway |
|---|---|---|---|---|
| Fabric | `tb-fab` | | 10.0.0.0/8 | |
| EVPN controller | `evpn-fab` | | ASN 65000 | |
| EVPN zone | `vmzone` | | | |
| Tenant VRF | `vrf_vmzone` | L3 10000 | | |
| VNet | `vnet100` | L2 100 | 10.100.0.0/24 | 10.100.0.1, anycast |
| VNet | `vnet200` | L2 200 | 10.200.0.0/24 | 10.200.0.1, anycast |
| Exit nodes | protium (primary), deuterium | | type-5 0.0.0.0/0 | LAN router 10.1.1.0/24 |

## Hardware

![The three MS-01s on the rack shelf, labelled Protium, Tritium and Deuterium](images/rack-front.jpg)
*Protium, tritium and deuterium, left to right. The two boxes on the right aren't part of this cluster.*

Three Minisforum MS-01s, each with 32 GB RAM and 2× 1 TB NVMe. Each node uses three networks:

- **`vmbr0`:** management, untagged to the management switch. Corosync and the GUI run here.
- **`vmbr1`:** a VLAN-aware bridge on `bond0` (802.3ad LACP, SFP+) for VM egress, trunked to the core switch.
- **Thunderbolt:** `thunderbolt0` and `thunderbolt1`, one point-to-point link to each of the other two nodes. The fabric and the overlay run here.

![Rear of the three MS-01s showing SFP+, 2.5G and braided USB4 cables](images/rack-back-cabling.jpg)
*SFP+ for the `vmbr1` bond, 2.5G for `vmbr0`, and the braided USB4 cables of the Thunderbolt ring.*

## Prerequisites

- Three nodes with two USB4 or Thunderbolt 4 ports each
- Three USB4/TB4 cables: protium–deuterium, protium–tritium, deuterium–tritium
- Proxmox VE 9.0 or later on every node (SDN fabrics arrived in 9.0)
- A Proxmox cluster already formed over the management network
- This repo copied to each node; the `cp` commands below run from the repo root

## Repo layout

```
.
├── README.md
├── configs
│   ├── etc
│   │   ├── modules
│   │   ├── pve/sdn
│   │   │   ├── controllers.cfg
│   │   │   ├── fabrics.cfg
│   │   │   ├── subnets.cfg
│   │   │   ├── vnets.cfg
│   │   │   └── zones.cfg
│   │   ├── systemd
│   │   │   ├── network
│   │   │   │   ├── 00-thunderbolt0.link
│   │   │   │   └── 00-thunderbolt1.link
│   │   │   └── system/frr.service.d
│   │   │       └── override.conf
│   │   └── udev/rules.d
│   │       └── 99-tb-ifup.rules
│   ├── frr
│   │   └── deuterium-running-config.txt
│   └── usr/local/bin
│       └── tb-ifup.sh
├── diagrams
└── images
```

Files under `configs/` mirror their path on the node. The `/etc/pve/sdn` files are reference copies of what the GUI writes. Create those objects in the GUI or with `pvesh`; don't copy the files into `/etc/pve`.

## Step 1: Thunderbolt networking

Do this on every node. It follows scyto's Thunderbolt networking gist with one change: the ports keep their kernel names, `thunderbolt0` and `thunderbolt1`, which the Proxmox VE 9 fabric accepts as they are.

### 1.1 Load the modules

[`configs/etc/modules`](configs/etc/modules) adds two lines to `/etc/modules`:

```
thunderbolt
thunderbolt-net
```

```
cp configs/etc/modules /etc/modules
modprobe thunderbolt
modprobe thunderbolt-net
ip -br link | grep thunderbolt
```

With the cables in, `thunderbolt0` and `thunderbolt1` should both be listed. If `/etc/modules` already has other entries, append the two lines instead of copying the file over it.

### 1.2 Pin the interface names

The kernel numbers `thunderboltN` in the order the links come up, so after a reboot `thunderbolt0` can land on the other cable. Pin each name to its PCI path. Find the paths:

```
udevadm info /sys/class/net/thunderbolt0 | grep ID_PATH=
udevadm info /sys/class/net/thunderbolt1 | grep ID_PATH=
```

On the MS-01 they're commonly `0000:00:0d.2` and `0000:00:0d.3`. Set `Path=` in each file to your values.

[`configs/etc/systemd/network/00-thunderbolt0.link`](configs/etc/systemd/network/00-thunderbolt0.link):

```ini
[Match]
Path=pci-0000:00:0d.2
Driver=thunderbolt-net

[Link]
MACAddressPolicy=none
Name=thunderbolt0
```

[`configs/etc/systemd/network/00-thunderbolt1.link`](configs/etc/systemd/network/00-thunderbolt1.link):

```ini
[Match]
Path=pci-0000:00:0d.3
Driver=thunderbolt-net

[Link]
MACAddressPolicy=none
Name=thunderbolt1
```

```
cp configs/etc/systemd/network/00-thunderbolt0.link /etc/systemd/network/
cp configs/etc/systemd/network/00-thunderbolt1.link /etc/systemd/network/
update-initramfs -u -k all
```

### 1.3 Bring the links up at boot

Thunderbolt net devices often appear after `networking.service` has run and stay down. A udev rule runs `tb-ifup.sh` whenever one appears, including after a cable is re-plugged. The script retries `ifup` up to 10 times and logs to `/var/log/tb-ifup.log`.

[`configs/usr/local/bin/tb-ifup.sh`](configs/usr/local/bin/tb-ifup.sh):

```bash
#!/bin/bash
# Bring up a Thunderbolt interface once the kernel has created it
IFACE="$1"
LOG="/var/log/tb-ifup.log"

for attempt in $(seq 1 10); do
    if ip link show "$IFACE" >/dev/null 2>&1; then
        echo "$(date -Is) ifup $IFACE (attempt $attempt)" >> "$LOG"
        if /usr/sbin/ifup "$IFACE" >> "$LOG" 2>&1; then
            exit 0
        fi
    fi
    sleep 3
done

echo "$(date -Is) ifup $IFACE FAILED after 10 attempts" >> "$LOG"
exit 1
```

[`configs/etc/udev/rules.d/99-tb-ifup.rules`](configs/etc/udev/rules.d/99-tb-ifup.rules):

```
ACTION=="add|move", SUBSYSTEM=="net", KERNEL=="thunderbolt0", RUN+="/usr/bin/systemd-run --no-block /usr/local/bin/tb-ifup.sh thunderbolt0"
ACTION=="add|move", SUBSYSTEM=="net", KERNEL=="thunderbolt1", RUN+="/usr/bin/systemd-run --no-block /usr/local/bin/tb-ifup.sh thunderbolt1"
```

FRR has to start after the network is up, or it comes up without its interfaces. [`configs/etc/systemd/system/frr.service.d/override.conf`](configs/etc/systemd/system/frr.service.d/override.conf):

```ini
[Unit]
Wants=network-online.target
After=network-online.target networking.service
```

```
cp configs/usr/local/bin/tb-ifup.sh /usr/local/bin/
chmod +x /usr/local/bin/tb-ifup.sh
cp configs/etc/udev/rules.d/99-tb-ifup.rules /etc/udev/rules.d/
mkdir -p /etc/systemd/system/frr.service.d
cp configs/etc/systemd/system/frr.service.d/override.conf /etc/systemd/system/frr.service.d/
udevadm control --reload-rules
systemctl daemon-reload
```

### 1.4 Check the MTU

The EVPN zone in step 4 uses an MTU of 8950. VXLAN adds 50 bytes, so both Thunderbolt ports need an MTU of at least 9000.

```
ip link show thunderbolt0
ip link show thunderbolt1
```

If either reports less, raise it in **Node → System → Network** before step 4.

## Step 2: OpenFabric underlay

Proxmox VE 9 configures OpenFabric or OSPF in the GUI and renders it into FRR. OpenFabric is IS-IS underneath, adapted for spine-leaf and mesh fabrics.

```
apt install frr frr-pythontools
```

In the GUI: **Datacenter → SDN → Fabrics → Add Fabric → OpenFabric**.

| Field | Value |
|---|---|
| Name | `tb-fab` (8 characters maximum) |
| IPv4 prefix | 10.0.0.0/8 |
| Hello interval | 1 |
| CSNP interval | 2 |

Then **Add Node** three times:

| Node | IPv4 | Interfaces |
|---|---|---|
| protium | 10.255.0.1 | `thunderbolt0`, `thunderbolt1` |
| deuterium | 10.255.0.2 | `thunderbolt0`, `thunderbolt1` |
| tritium | 10.255.0.3 | `thunderbolt0`, `thunderbolt1` |

Apply with **Datacenter → SDN → Apply**, or:

```
pvesh set /cluster/sdn
```

![The tb-fab OpenFabric fabric in the Proxmox GUI with three nodes](images/pve-sdn-fabrics.png)
*`tb-fab` with IPv4 prefix 10.0.0.0/8, one loopback and two Thunderbolt ports per node.*

The GUI writes [`configs/etc/pve/sdn/fabrics.cfg`](configs/etc/pve/sdn/fabrics.cfg). What it renders into FRR is in [`configs/frr/deuterium-running-config.txt`](configs/frr/deuterium-running-config.txt). The lines worth knowing:

| Line | What it does |
|---|---|
| `interface dummy_tb-fab` / `openfabric passive` | Advertises the loopback without forming adjacencies on it |
| `openfabric hello-interval 1`, `csnp-interval 2` | Faster neighbor detection and database sync than the defaults of 3 s and 10 s |
| `net 49.0001.0102.5500.0002.00` | Area 49.0001. The system ID encodes the loopback 010.255.000.002 |
| `set src 10.255.0.2` | Traffic to OpenFabric routes leaves from the loopback, which the VTEP needs |

**Verify.** On each node:

```
vtysh -c "show openfabric neighbor"
vtysh -c "show openfabric topology"
ip route show | grep 10.255
```

Each node should have two OpenFabric neighbors and a /32 route to each remote loopback. Then ping loopback to loopback, here from protium:

```
ping -c 3 -I 10.255.0.1 10.255.0.2
ping -c 3 -I 10.255.0.1 10.255.0.3
```

![show openfabric neighbor on deuterium: protium on thunderbolt0, tritium on thunderbolt1, both Up](images/openfabric-neighbor-deuterium.png)
*Deuterium's OpenFabric neighbors: protium on `thunderbolt0` and tritium on `thunderbolt1`, both Up.*

The GUI shows the same per node: click `tb-fab` under the node in the resource tree.

![Protium's tb-fab neighbors in the Proxmox GUI: tritium and deuterium Up](images/pve-fabric-neighbors-protium.png)
*Neighbors on protium: tritium and deuterium, both Up.*

![Protium's tb-fab interfaces: dummy_tb-fab loopback, thunderbolt0 and thunderbolt1 point-to-point, all Up](images/pve-fabric-interfaces-protium.png)
*Interfaces on protium: the `dummy_tb-fab` loopback and both Thunderbolt ports as point-to-point, all Up.*

![Protium's tb-fab routes in the Proxmox GUI](images/pve-fabric-routes-protium.png)
*Routes on protium: a /32 to each remote loopback, and two equal-cost paths to 10.0.23.0/30, the link protium isn't on.*

## Step 3: Measure the links

With the loopbacks reachable, test each cable with iperf3. Loopback to loopback between two nodes takes the direct link.

```
apt install iperf3
```

On deuterium:

```
iperf3 -s
```

On protium, one direction and then both at once:

```
iperf3 -c 10.255.0.2 -t 30
iperf3 -c 10.255.0.2 -t 30 --bidir
```

Repeat for protium to tritium (10.255.0.3) and deuterium to tritium.

![iperf3 from protium to deuterium holding 19 to 20 Gbits/sec](images/iperf3-protium-deuterium.png)
*`iperf3 -c 10.255.0.2 -t 30` from protium over the protium–deuterium cable.*

A single stream held 19 to 20 Gb/s every second, with a handful of retransmits and the congestion window settling at 4 MB. Each USB4 port has two 20 Gb/s lanes, but `thunderbolt-net` moves frames in software and runs out of CPU before the cable is full. Proxmox forum users report around 26 Gb/s after tuning.

## Step 4: EVPN controller, zone and VNets

Do this once, from any node. `/etc/pve/sdn` is shared across the cluster.

### 4.1 Controller

**Datacenter → SDN → Options → Controllers → Add → EVPN**

| Field | Value |
|---|---|
| ID | `evpn-fab` |
| ASN | 65000 |
| Fabric | `tb-fab` |

Bound to the fabric, the controller derives its iBGP peers from the fabric nodes, so there's no peer list to maintain. Result: [`configs/etc/pve/sdn/controllers.cfg`](configs/etc/pve/sdn/controllers.cfg).

```
evpn: evpn-fab
        asn 65000
        fabric tb-fab
```

![SDN Options: controller evpn-fab of type evpn, IPAM pve](images/pve-sdn-options.png)
*One controller, `evpn-fab`, and the built-in PVE IPAM.*

### 4.2 Zone

**Datacenter → SDN → Zones → Add → EVPN**

| Field | Value |
|---|---|
| ID | `vmzone` |
| Controller | `evpn-fab` |
| VRF-VXLAN tag | 10000 |
| MTU | 8950 |
| IPAM | `pve` |
| Exit nodes | `protium`, `deuterium` |
| Primary exit node | `protium` |

The zone owns the tenant VRF, `vrf_vmzone`, and its L3 VNI 10000. The MTU is 8950 because VXLAN costs 50 bytes: inner Ethernet (14), VXLAN (8), UDP (8) and outer IPv4 (20). Result: [`configs/etc/pve/sdn/zones.cfg`](configs/etc/pve/sdn/zones.cfg).

The exit nodes announce a type-5 default route into `vrf_vmzone`, so traffic leaving the VNets heads for protium. For return traffic, the LAN router (10.1.1.0/24) needs static routes to both VNet prefixes via protium's management address:

| Destination | Next hop |
|---|---|
| 10.100.0.0/24 | 10.1.1.11 |
| 10.200.0.0/24 | 10.1.1.11 |

![SDN Zones: vmzone, type evpn, MTU 8950, IPAM pve](images/pve-sdn-zones.png)
*The EVPN zone with its 8950-byte MTU.*

### 4.3 VNets and subnets

**Datacenter → SDN → VNets → Create**, then **Subnets → Create** on each VNet:

| VNet | Alias | Tag (L2 VNI) | Subnet | Gateway | SNAT |
|---|---|---|---|---|---|
| `vnet100` | vlan100 | 100 | 10.100.0.0/24 | 10.100.0.1 | off |
| `vnet200` | vlan200 | 200 | 10.200.0.0/24 | 10.200.0.1 | off |

The same for `vnet200` from the CLI:

```
pvesh create /cluster/sdn/vnets --vnet vnet200 --zone vmzone --tag 200 --alias vlan200
pvesh create /cluster/sdn/vnets/vnet200/subnets --subnet 10.200.0.0/24 --type subnet --gateway 10.200.0.1
```

The subnet gateway becomes an anycast gateway: the same IP and MAC on every node. Results: [`vnets.cfg`](configs/etc/pve/sdn/vnets.cfg) and [`subnets.cfg`](configs/etc/pve/sdn/subnets.cfg).

### 4.4 Apply

```
pvesh set /cluster/sdn
```

![VNets vnet100 and vnet200 in zone vmzone, with the 10.100.0.0/24 subnet and gateway 10.100.0.1](images/pve-sdn-vnets-subnet.png)
*Both VNets in `vmzone`, and the `vnet100` subnet with its anycast gateway.*

The BGP section Proxmox renders is in [`configs/frr/deuterium-running-config.txt`](configs/frr/deuterium-running-config.txt). Each node peers with the other two loopbacks in peer group `VTEP`, with BFD and `update-source dummy_tb-fab`. `no bgp default ipv4-unicast` leaves `l2vpn evpn` as the only address family, and `advertise-all-vni` advertises every local VNI without per-VNI configuration.

## Step 5: Verify BGP EVPN

![SDN status: tb-fab ok and vmzone available on all three nodes](images/pve-sdn-status.png)
*`tb-fab` is ok and `vmzone` is available on every node.*

On each node:

```
vtysh -c "show bgp l2vpn evpn summary"
vtysh -c "show evpn vni 100"
vtysh -c "show bgp peer-group"
vtysh -c "show bfd peers"
```

Both peers should be Established, both in `VTEP` with no other peer group, and both BFD sessions up. This summary was captured with only `vnet100` applied, so each peer sends one type-3 route. With both VNets and no VMs running, expect two per peer.

```
deuterium# show bgp l2vpn evpn summary
BGP router identifier 10.255.0.2, local AS number 65000 VRF default vrf-id 0
Peers 2, using 47 KiB of memory
Peer groups 1, using 64 bytes of memory

Neighbor            V    AS   MsgRcvd MsgSent  Up/Down  State/PfxRcd  PfxSnt
protium(10.255.0.1) 4 65000        13      14 00:00:26             1       1
tritium(10.255.0.3) 4 65000        13      13 00:00:27             1       1
```

The type-3 routes build each node's flood list. On tritium, both remote VTEPs are present for VNI 100:

```
tritium# show evpn vni 100
VNI: 100
 Type: L2
 Tenant VRF: vrf_vmzone
 VxLAN interface: vxlan_vnet100
 Local VTEP IP: 10.255.0.3
 Remote VTEPs for this VNI:
  10.255.0.2 flood: HER
  10.255.0.1 flood: HER
```

`HER` is head-end replication: broadcast frames go to each remote VTEP as a unicast copy, so the underlay needs no multicast.

To see every VNI with its route distinguisher and route targets:

```
vtysh -c "show bgp l2vpn evpn vni"
```

![show bgp l2vpn evpn vni on deuterium: VNIs 100, 200 and 10000](images/evpn-vni.png)
*Deuterium: L2 VNIs 100 and 200 and L3 VNI 10000, all in `vrf_vmzone`, with head-end replication for BUM traffic.*

## Step 6: Test with VMs

Four small VMs, placed so every path gets exercised:

| VM | VMID | Node | VNet | IP / gateway |
|---|---|---|---|---|
| VM-A | 101 | protium | vnet100 | 10.100.0.11/24, gw 10.100.0.1 |
| VM-B | 301 | tritium | vnet100 | 10.100.0.12/24, gw 10.100.0.1 |
| VM-C | 201 | deuterium | vnet200 | 10.200.0.21/24, gw 10.200.0.1 |
| VM-D | 102 | protium | vnet200 | 10.200.0.22/24, gw 10.200.0.1 |

A VNet attaches like a bridge. With a cloud-init template, set the NIC and address in one command, each on the node that hosts the VM:

```
qm set 101 --net0 virtio,bridge=vnet100 --ipconfig0 ip=10.100.0.11/24,gw=10.100.0.1
qm set 301 --net0 virtio,bridge=vnet100 --ipconfig0 ip=10.100.0.12/24,gw=10.100.0.1
qm set 201 --net0 virtio,bridge=vnet200 --ipconfig0 ip=10.200.0.21/24,gw=10.200.0.1
qm set 102 --net0 virtio,bridge=vnet200 --ipconfig0 ip=10.200.0.22/24,gw=10.200.0.1
```

![Proxmox resource tree: VM-C on deuterium, VM-A and VM-D on protium, VM-B on tritium](images/pve-resource-tree.png)
*The test VMs across the three nodes, plus the Ubuntu 24.04 template on deuterium (VMID 9000).*

### 6.1 Ping from VM-C

From VM-C on deuterium:

```
ping -c 4 10.100.0.11
ping -c 4 10.100.0.12
ping -c 4 10.200.0.22
```

![Pings from VM-C to VM-A and VM-B with TTL 62, and to VM-D with TTL 64](images/ping-from-vm-c.png)
*VM-C (10.200.0.21) pinging VM-A, VM-B and VM-D.*

All three answered with no loss, averaging 1.2 to 1.3 ms. The TTL shows the path:

- **VM-D, TTL 64.** Same subnet, other node. The frame is bridged across L2 VNI 200 and nothing routes it.
- **VM-A and VM-B, TTL 62.** Other subnet. Deuterium's anycast gateway routes the packet into `vrf_vmzone`, encapsulates it with L3 VNI 10000, and the destination node routes it again into `vnet100`. Two routing hops is symmetric IRB.

```mermaid
flowchart LR
    C["VM-C on deuterium<br/>vnet200 · 10.200.0.21"] --> GW["deuterium anycast GW<br/>10.200.0.1 in vrf_vmzone"]
    GW --> R1["VRF lookup<br/>10.100.0.11/32 via 10.255.0.1"]
    R1 --> L3["VXLAN L3 VNI 10000<br/>outer 10.255.0.2 → 10.255.0.1<br/>inner dst MAC = protium router MAC"]
    L3 --> R2["protium vrf_vmzone<br/>10.100.0.11 connected on vnet100"]
    R2 --> A["VM-A on protium<br/>vnet100 · 10.100.0.11"]
```

### 6.2 Check the routes

On deuterium:

```
vtysh -c "show evpn mac vni 200"
vtysh -c "show evpn arp-cache vni 200"
vtysh -c "show evpn rmac vni 10000"
vtysh -c "show ip route vrf vrf_vmzone"
```

VM-D's MAC should show as remote behind 10.255.0.1, with its IP in the ARP cache. `show evpn rmac` should list protium's and tritium's router MACs. The VRF table should hold `10.100.0.11/32` via 10.255.0.1 and `10.100.0.12/32` via 10.255.0.3.

The GUI shows the same tables per node: click `vmzone` under the node, then **IP-VRF** or **MAC-VRFs**. From protium's side, the VRF holds host routes to the two remote VMs, while VM-A and VM-D sit in its connected subnets.

![Protium's IP-VRF for zone vmzone](images/pve-zone-ipvrf-protium.png)
*IP-VRF on protium: both subnets connected, the anycast gateways as local /32s, and BGP host routes to VM-B on tritium and VM-C on deuterium.*

![Protium's MAC-VRF for vnet100](images/pve-zone-macvrf-vnet100-protium.png)
*MAC-VRF for `vnet100` on protium: VM-A local behind 10.255.0.1 and VM-B behind tritium (10.255.0.3).*

![Protium's MAC-VRF for vnet200](images/pve-zone-macvrf-vnet200-protium.png)
*MAC-VRF for `vnet200` on protium: VM-C behind deuterium (10.255.0.2) and VM-D local behind 10.255.0.1. Each VM's IPv6 link-local address is learned too.*

### 6.3 Same node, other subnet

VM-A to VM-D is routed inside protium's VRF and never encapsulated. Run a capture on protium while VM-A pings 10.200.0.22; both should stay empty:

```
tcpdump -ni thunderbolt0 udp port 4789
tcpdump -ni thunderbolt1 udp port 4789
```

### 6.4 Route types

| Type | Name | In this fabric |
|---|---|---|
| 1 | Ethernet auto-discovery | None; nothing is multihomed |
| 2 | MAC/IP advertisement | A MAC route plus a MAC/IP route for each address, IPv4 and IPv6 link-local: three per VM, 12 in all |
| 3 | Inclusive multicast (IMET) | One per node per L2 VNI: 3 × 2 = 6 |
| 4 | Ethernet segment | None; nothing is multihomed |
| 5 | IP prefix | The exit nodes' default route (0.0.0.0/0 and ::/0), with protium as primary |

```
vtysh -c "show bgp l2vpn evpn route type multicast"
vtysh -c "show bgp l2vpn evpn route type macip"
vtysh -c "show bgp vrf vrf_vmzone"
```

![show bgp l2vpn evpn route type multicast on deuterium: six type-3 routes](images/evpn-type3-routes.png)
*Six type-3 routes on deuterium, one per node per L2 VNI: RD :3 carries VNI 100 (RT 65000:100) and RD :4 carries VNI 200 (RT 65000:200).*

![show bgp l2vpn evpn route type macip on deuterium](images/evpn-type2-routes.png)
*Type-2 routes on deuterium. Each VM has a MAC route, an IPv4 MAC/IP route and an IPv6 link-local one. Only the IPv4 route carries the L3 route target 65000:10000 and protium's router MAC, which symmetric IRB needs.*

![show bgp vrf vrf_vmzone on deuterium: ::/0 via protium](images/bgp-vrf-vmzone.png)
*Deuterium's VRF table: one BGP route, ::/0 from protium, the primary exit node, imported from a type-5 route.*

## Results

| Test | Result |
|---|---|
| iperf3, protium to deuterium, single stream | 19 to 20 Gb/s |
| OpenFabric adjacencies | 2 per node |
| BGP EVPN sessions | 2 per node, Established, BFD up |
| VNI 100 flood list | 2 remote VTEPs per node, HER |
| EVPN routes on deuterium | 6 type-3, 12 type-2, default route as type-5 from protium |
| VM-C to VM-D: same subnet, other node | 0% loss, TTL 64, bridged over VNI 200 |
| VM-C to VM-A and VM-B: other subnet | 0% loss, TTL 62, routed over VNI 10000 |
| Round-trip time, VM to VM across nodes | 1.2 to 1.3 ms average |

## References

- [Proxmox VE documentation: Software-Defined Network](https://pve.proxmox.com/pve-docs/chapter-pvesdn.html)
- scyto, [Thunderbolt Networking Setup](https://gist.github.com/scyto/67fdc9a517faefa68f730f82d7fa3570) (GitHub gist)
- [FRRouting documentation: OpenFabric](https://docs.frrouting.org/en/latest/fabricd.html)
- [FRRouting documentation: EVPN](https://docs.frrouting.org/en/latest/evpn.html)
- [RFC 8365: A Network Virtualization Overlay Solution Using Ethernet VPN (EVPN)](https://www.rfc-editor.org/rfc/rfc8365)
- Brandon Lee, [Is Proxmox SDN Worth It for a Home Lab?](https://www.virtualizationhowto.com/2026/04/is-proxmox-sdn-worth-it-for-a-home-lab/), Virtualization Howto, April 2026
