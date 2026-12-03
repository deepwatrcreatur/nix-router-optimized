# Router HA Pair Guide

This is the shortest practical guide for setting up a two-node
`router` / `router-backup` style VRRP pair with `nix-router-optimized`.

If you are not sure where to start:

1. make `router-ha` own the shared LAN VIP and WAN interface
2. keep Chrony shared on both nodes
3. only place clearly single-owner units in `singleActiveUnits`
4. test failover on the backup node before touching the primary

This guide is intentionally narrower than "full appliance HA." It shows the
currently validated pattern, not every possible topology. Where the design
comes from, and how it compares with OPNsense, NethSecurity and VyOS pairs, is
in [`router-ha-prior-art.md`](./router-ha-prior-art.md).

## What This Pattern Does

- gives both nodes a shared VRRP identity
- lets the promoted node own WAN activity
- lets the promoted node start specific single-owner systemd units
- keeps selected services shared on both nodes

## WAN Ownership

Only the VRRP master has its WAN link up. router-ha sets
`ActivationPolicy=manual` on the WAN's `.network` (detected automatically
for `router-networking` WANs, otherwise set `services.router-ha.wan.network`),
so systemd-networkd never raises the WAN by itself, at boot or when it
restarts during a `nixos-rebuild switch`.

- **Promotion:** set the cloned MAC (while the link is down), then
  `networkctl up` and `networkctl reconfigure` on the WAN only. DHCPv4,
  DHCPv6 and prefix delegation start fresh with the cloned MAC.
- **Demotion and fault:** `networkctl down` on the WAN.
- LAN, management and systemd-networkd itself are never restarted. Earlier
  versions restarted systemd-networkd on promotion, which bounced every link
  at the moment of failover.

Evaluation checks that `wan.network` names a network whose
`matchConfig.Name` is `wan.interface` (a typo would otherwise create a new,
empty network and leave the real WAN automatic), and that the network does
not set `MACAddress` to something other than `clonedMac`: `networkctl
reconfigure` re-applies it and would undo the clone before DHCP starts.

A failed `networkctl reconfigure` does not demote the node: keepalived stays
MASTER without a working WAN, as it did with the earlier networkd restart.
Tracking WAN health in VRRP priority is not implemented yet.

Do not set `ActivationPolicy=always-down` on the WAN of an HA node (a common
way to park a cold standby): `networkctl up` refuses always-down links, and
the module system reports the conflicting definition.

The VM test `vm-router-ha-wan-failover` checks all of this on two routers
with a simulated ISP (DHCPv4 tied to the cloned MAC, DHCPv6 with prefix
delegation): election, failover, fail-back, a networkd restart on the
standby, and no link or static-address change on LAN or management. A planned
failover there takes about 4 s from `systemctl stop keepalived` to the new
master holding the VIP, the IPv4 lease and a delegated prefix.

DHCP identity: with `clonedMac` set, `wan.sharedDhcpIdentity` (on by
default) gives both nodes' WAN the same DHCPv4 and DHCPv6 identity: a
link-layer DUID built from the cloned MAC (`00:01:<mac>`) and an IAID from
its last four bytes. Without it each node sends its own machine-id DUID, and
an ISP that binds the lease or the delegated prefix to the DUID hands the
new master a different prefix, so LAN clients renumber. Enabling it changes
the DUID once, which can move the delegated prefix at the next renewal; set
it to `false` to keep the old DUID. Values you set yourself in the WAN
network's `dhcpV4Config`/`dhcpV6Config` win (`mkDefault`).

Lease release: demotion runs `networkctl down`, which takes the WAN link down
before systemd-networkd's DHCP client stops, so no DHCP RELEASE reaches the
ISP and the new master renews the binding the old one held.
`vm-router-ha-wan-failover` checks that the simulated ISP sees no RELEASE
across failover and fail-back. This matters for ISPs that hold a released
address for a cooldown (see [`router-ha-prior-art.md`](./router-ha-prior-art.md)).

A reconfigure is different: when networkd reapplies the WAN `.network` while
the link is up (a deploy that changes it), it restarts the DHCP clients, and
with networkd's default `SendRelease=yes` they release first. router-ha
therefore defaults `SendRelease=no` for DHCPv4 and DHCPv6 on the WAN network.
Set it on the network to override. The VM test reconfigures the MASTER's WAN
and checks that the address and the delegated prefix stay, with no RELEASE.

With `clonedMac`, router-ha also disables duplicate address detection on
the WAN (`IPv6DuplicateAddressDetection = 0`). On a planned handover the old
master still holds the shared link-local address for a moment; DAD on the
new master then marked it `dadfailed` permanently and DHCPv6 never started.
VRRP already keeps the clone on one node.

`vm-router-ha-wan-failover` checks that the simulated ISP, which binds PD
to the DUID and IAID, delegates the same /56 to both nodes across failover
and fail-back. With the shared identity off, the peer gets a different /56.

DHCPv6 and prefix delegation also start only
after the new master hears a Router Advertisement; most ISPs answer the
router solicitation at once, but one that only sends slow periodic RAs
delays IPv6 after a failover. `DHCPv6Config.WithoutRA = "solicit"` on the
WAN network removes that dependency.

## Transition Order

keepalived would normally start a separate notify script for every state
change without waiting for the previous one, so a MASTER immediately followed
by FAULT could raise the WAN after the FAULT script had taken it down.
router-ha instead uses keepalived's `vrrp_notify_fifo`: one long-running
reader (`/run/router-ha/notify.fifo`) applies MASTER, BACKUP, FAULT and STOP
one at a time, in the order keepalived sent them. Single-active units are
started and stopped with `--no-block`, so a slow unit cannot hold up the next
transition. `vm-router-ha-pair` feeds MASTER and FAULT back to back and checks
that the node ends in FAULT with its WAN and owned units down.

A keepalived reload (`systemctl reload keepalived`) replaces the reader.
keepalived replays BACKUP and FAULT to the new reader
(`fifo_write_vrrp_states_on_reload`) but not MASTER, and the reload can kill
a MASTER transition half-way, with the WAN down. The MASTER script therefore
marks `/run/router-ha/master-pending` while it runs; a new reader that finds
the marker while the node holds the VIP runs the MASTER transition again. The
transition scripts are idempotent, so repeating one is safe.

## What This Pattern Does Not Do Automatically

- it does **not** make every LAN-facing service follow promotion by default
- it does **not** define the right ownership model for Chrony automatically
- it does **not** imply Kea DHCP HA clustering; that remains a separate choice

See [`router-ha-ownership.md`](./router-ha-ownership.md) for the support
boundary and [`router-dhcp-single-active.md`](./router-dhcp-single-active.md)
for the current DHCP posture guidance.

## Copyable Shape

The repo ships a schematic sample in
[`examples/router-ha-pair-example.nix`](../examples/router-ha-pair-example.nix).
Treat it as a starting point, not a finished deployment.

The example is split into:

- `common`: settings shared by both nodes
- `master`: the preferred primary node
- `backup`: the standby node

The important idea is to keep the shared settings in one place and only vary
role/priority per node.

## Delayed Fail-Back (`preemptDelay`)

By default the node with `role = "master"` starts as MASTER and takes the VIP
back the moment it returns. Set `services.router-ha.preemptDelay` (seconds,
0–1000) on every node to make a recovered higher-priority node wait as
BACKUP before preempting:

```nix
services.router-ha = {
  priority = 110;      # preferred node; peers use lower priorities
  preemptDelay = 300;  # wait 5 minutes before taking the VIP back
};
```

With `preemptDelay` set, every node starts as BACKUP and priority alone
picks the master (keepalived ignores `preempt_delay` on an instance that
starts as MASTER). Failover away from a dead master is not delayed; only the
return is. Each fail-back moves the single-active units (WAN, DHCP, DDNS),
so fewer of them means fewer short outages when a primary flaps.

The delay also applies after a crash: keepalived's unit restarts it
(`Restart=always`), and the restarted daemon comes back as BACKUP and waits.
It applies after the master's LAN link returns from FAULT and after a
reboot too; through boot the WAN stays down (`ActivationPolicy=manual`).

### Peer wait

keepalived applies `preempt_delay` only while it hears a MASTER. A node that
hears no advert for three advert intervals (about 3 s) decides the MASTER is
dead and takes over at once. After a reboot, a switch port can carry link
but not forward frames for several seconds or more (spanning-tree listening
and learning on a port that is not edge/portfast). A real pair hit this: the
rebooted preferred node's keepalived started 8 s after its LAN carrier, heard
nothing, and was MASTER 3 s later, without the 300 s hold.

With `preemptDelay` set, router-ha therefore holds keepalived's start until
it captures a VRRP advert for its `vrrpId` on `vrrpInterface`, or
`peerWaitSec` (default 60) passes. A node with a live peer starts as soon as
the port forwards; a node whose peer is down starts after the full wait, so
a cold start of both nodes or a lone node costs `peerWaitSec` extra. Set
`peerWaitSec = 0` on a node without a peer. Making router ports edge ports
on the switch is still worth doing: it shortens every boot.

### Unicast peers

VRRP adverts go to a multicast group (224.0.0.18, ff02::12) by default.
Some LANs do not deliver it between the two routers: a managed switch with
IGMP snooping or multicast filtering can drop VRRP multicast on one port
while UDP multicast, broadcast and unicast still pass, and the drop can be
one-way. The deaf node then decides the MASTER is dead three advert
intervals after every start and takes over, so neither `preemptDelay` nor
the peer wait holds; the pair only looks healthy because the other node
hears the higher priority and steps aside. A real pair hit this on a 10G
managed switch.

To test a LAN, stop keepalived on one node and capture on its
`vrrpInterface` while the other node is MASTER:

```sh
tcpdump -i <vrrpInterface> -c 3 -n 'ip proto 112'   # IPv6 VIP: 'ip6[6] = 112'
```

No packets means the node is deaf. List each node's peer instead:

```nix
# node A (10.10.10.2)                 # node B (10.10.10.3)
services.router-ha.unicastPeers = [ "10.10.10.3" ];
services.router-ha.unicastPeers = [ "10.10.10.2" ];
```

Each node lists the other's own address on `vrrpInterface` (not the VIP),
in the VIP's family. keepalived then sends adverts only to those addresses.
`unicastSrcIp` overrides the source address, which otherwise is the
interface's primary address. With an IPv6 VIP it is required: set it to the
address the peer lists, because keepalived otherwise binds its receive
socket to a link-local address and never sees the peer's adverts.
Evaluation rejects a peer that is not a valid address of the VIP's family,
has a prefix length, or is the VIP in any spelling, because keepalived
skips such an entry and falls back to multicast.

Switching an existing pair: keepalived drops adverts of the other kind
("Expected unicast packet but received multicast packet"), so a pair with
one node on each becomes two MASTERs, both holding the VIP and the WAN.
Stop keepalived on the BACKUP and keep it stopped (`systemctl mask
--runtime keepalived`) while you deploy it, deploy the MASTER, then unmask
and start the BACKUP. The gateway is down from the MASTER's keepalived
restart until it starts again, which with `peerWaitSec` includes the full
wait, because the stopped peer sends nothing.

## Switches Between the Routers

Most home and small-office pairs connect through cheap switches, managed or
not, often more than one between the two routers. Three switch behaviours
broke or delayed failover on the maintainer's pair; none needs switch
configuration to work around.

| Switch behaviour | Symptom | What router-ha does |
| --- | --- | --- |
| VRRP multicast (224.0.0.18, ff02::12) dropped on some ports, one way, while UDP multicast and unicast pass. Seen on a managed switch and on "unmanaged" switches that snoop IGMP internally | a node never hears its peer: it takes over about 3 s after every start, ignoring `preemptDelay`, and both nodes can be MASTER | set [`unicastPeers`](#unicast-peers) on both nodes |
| A port does not forward for several seconds after link-up (spanning tree listening and learning on managed switches; also slow link negotiation) | after a reboot the preferred node hears nothing, takes over at once, or misses the peer's connection table | [`peerWaitSec`](#peer-wait) holds keepalived until the peer is heard; `conntrackSync` repeats its resync request for a minute |
| A WAN switch or media converter whose upstream link drops while the router's link stays up | the MASTER has carrier but no internet | [`wan.healthCheck`](#wan-health-tracking-wanhealthcheck) hands over within seconds |

Checks before trusting a pair, from a node with its keepalived stopped while
the other is MASTER:

```sh
tcpdump -i <vrrpInterface> -c 3 -n 'ip proto 112'      # adverts arrive? if not: unicastPeers
journalctl -u keepalived -b | grep -E 'heard|Entering' # after a reboot: BACKUP, not MASTER
```

If the switch is managed and you can change it, edge (portfast) ports for
both routers' LAN and sync links shorten every boot, and disabling multicast
filtering on their ports removes the need for `unicastPeers`. With unmanaged
switches, rely on the options above; the drills in the homelab ran through
several unmanaged switches and one managed one.

## Connection State Sync

Without state sync, the new MASTER has no conntrack entries for flows the old
one forwarded. Traffic through NAT then has no mapping: the first packet
from the internet for an existing connection reaches the router's own WAN
address and is dropped or reset, so downloads, SSH sessions and calls break
on every failover and fail-back.

`services.router-ha.conntrackSync` runs conntrackd in FTFW mode (reliable
replication with acknowledgements) and sends every flow event to the peer
over unicast UDP, normally on the management segment:

```nix
# node A                                    # node B
services.router-ha.conntrackSync = {        services.router-ha.conntrackSync = {
  enable = true;                              enable = true;
  interface = "eno1";                         interface = "eno1";
  localAddress = "192.168.100.2";             localAddress = "192.168.100.3";
  peerAddress = "192.168.100.3";              peerAddress = "192.168.100.2";
  ignoreAddresses = [ "10.10.10.2" ];         ignoreAddresses = [ "10.10.10.3" ];
};                                          };
```

The BACKUP keeps the MASTER's flows in conntrackd's external cache, not in
its kernel. Transitions drive it:

| Transition | conntrackd commands | Why |
|---|---|---|
| MASTER | `-c` commit before the WAN comes up; `-f` flush, `-R` resync, `-B` bulk send after it | the first returning packets find their NAT entries; the rest is not time-critical |
| BACKUP, FAULT, STOP | stop conntrackd, take the WAN down, start conntrackd again; then `-t` (not on STOP) | see below |

Taking the WAN down makes the kernel delete that interface's masquerade
entries. A running conntrackd would send those deletes to the peer, which is
taking over and needs the entries, so conntrackd is stopped (by signal, since
a `systemctl stop` job would wait for keepalived's own stop) until the WAN is
down. Restarted, it fetches the new MASTER's whole table (`StartupResync`),
which also refills a BACKUP whose conntrackd restarted for any other reason.
`-t` then expires the flows this node forwarded as MASTER. In the VM test the
peer always committed before the deletes arrived, so the stop guards a
timing window the test cannot force.

Every conntrackd command has a 10 s timeout and never fails the transition,
so a dead conntrackd costs state, not the failover; only the commit runs
before the WAN. keepalived starts after conntrackd.
With router-firewall, the module opens the sync port to the peer's address on
the sync interface only. `conntrackd -s` (statistics), `-i` (this node's
cache) and `-e` (the peer's flows) work by hand; the config is also at
`/etc/conntrackd/conntrackd.conf`.

Notes:

- The whole thing depends on the new MASTER presenting the same public
  address, which the cloned MAC and shared DHCP identity give
  ([WAN Ownership](#wan-ownership)). With a different WAN address the synced
  NAT entries are useless.
- Flowtable-offloaded flows are covered. A bulk resync copies the MASTER's
  kernel table with `IPS_OFFLOAD` set; conntrack-tools 1.4.8 commits it as
  is, and the kernel ignores status bits userspace may not set. The VM test
  restarts the BACKUP's conntrackd so its copy of an offloaded stream comes
  from a bulk resync, then cuts the MASTER's power.
- List the node's own LAN and WAN addresses in `ignoreAddresses`: flows that
  end on the router itself (SSH to the router, its DNS) mean nothing to the
  peer. Loopback and the sync addresses are always ignored.
- On a BACKUP or FAULT transition `-t` deletes, five seconds later, every
  entry in that node's kernel that the filter does not ignore, active or not.
  That is why the node's own addresses belong in `ignoreAddresses`: a
  connection to or from the router itself on an address not listed there
  loses its entry, and its replies are dropped as new.
- With `conntrackSync`, `net.netfilter.nf_conntrack_tcp_be_liberal` defaults
  to 1. A committed TCP entry lacks the old MASTER's exact window tracking,
  and strict tracking dropped in-flight segments as invalid after a
  fail-back in the VM test. Liberal tracking still checks state and
  addresses, but no longer drops a segment for being out of window, which
  makes injecting a forged RST into a known connection somewhat easier.
- A BACKUP's own long-lived connections (tailscaled's UDP, for example)
  leave through the MASTER, which NATs them; the BACKUP's own entry for
  such a flow has no NAT. When the BACKUP is promoted, the commit replaces
  that entry with the MASTER's synced, NATed one, so the flow keeps working
  (`vm-router-ha-conntrack-sync`). Without `conntrackSync` the un-NATed
  entry would stay and the flow would leave the WAN with a LAN source
  address until it goes quiet long enough to expire.
- A pulled WAN cable on the MASTER: on carrier loss networkd drops the
  WAN's DHCP address, and the kernel deletes the masquerade entries bound to
  it, while the node is still MASTER; conntrackd would sync those deletes to
  the peer before the WAN health check yields. With `conntrackSync` and
  `wan.healthCheck`, router-ha sets `IgnoreCarrierLoss` on the WAN network to
  the check's detection time plus 10 s, so the address and the entries stay
  until the demotion (which stops conntrackd first). The demotion also
  flushes the WAN's IPv4 address, which IgnoreCarrierLoss would otherwise
  keep. `vm-router-ha-conntrack-sync` cuts the MASTER's WAN carrier during a
  stream; without the setting the stream dies.
- `StartupResync` sends a single request. Right after a boot the sync port
  can still be learning on the switch (spanning tree), and on the live pair
  the request was lost: the rebooted BACKUP missed the MASTER's long-running,
  flowtable-offloaded flows, which send no further events. A
  `conntrackd-resync` oneshot repeats the request 5, 15, 30 and 60 s after
  every conntrackd start; a duplicate only makes the peer resend its table.
  The VM test drops the first request on purpose.
- `localAddress` must be the sync interface's primary address. conntrackd
  binds only its receive socket; the kernel picks the source of what it
  sends, and the peer's firewall rule accepts only `peerAddress`.
- SECURITY: conntrackd does not authenticate its peer. Anything that can send
  from `peerAddress` on the sync segment can insert flows that the next
  MASTER commits. Run sync on a segment only the two routers share (a
  management network or a direct cable), as for VRRP's PASS authentication.

## WAN Health Tracking (`wan.healthCheck`)

VRRP adverts travel on the LAN, so by default a master whose WAN is dead
(the DHCP lease never came back, a NIC or cable fails with carrier still up,
`networkctl reconfigure` failed) keeps the VIP. Enable the health check on
both nodes to hand over in that case:

```nix
services.router-ha.wan.healthCheck = {
  enable = true;
  # targets = [ "1.1.1.1" "9.9.9.9" ];  # default: ARP the WAN's default gateway
};
```

While a node is master it probes the WAN every `interval` seconds (default
1, with a `timeoutMs` of 500; the probe must leave at least 300 ms of the
interval for the check's own start-up, or keepalived skips overlapping
runs). After `failures` consecutive failures
(default 3), and only once `startupGraceSec` (default 30) has passed since
promotion so DHCP can finish, it:

1. **yields**: the check enters keepalived FAULT, which sends a priority-0
   advert, so the peer takes over at once. This bypasses `preemptDelay`; a
   plain priority drop would make the peer wait `preemptDelay` first;
2. **pins** its own priority to 1 (`/run/router-ha/wan-penalty` holds `1`),
   so it does not preempt straight back.

A pinned node never yields again. If the peer's WAN is bad too (the ISP
itself is down), the peer yields back to the pinned node, which stays
master: the LAN VIP, DHCP and DNS stay up on one node instead of both
sitting in FAULT. When the peer is missing, the yield still costs a few
seconds: the node leaves FAULT after about 3 s and reclaims the VIP after
keepalived's master-down timer, then stays master pinned. The check needs
`priority` below 255, because keepalived never lowers address-owner
priority.

A backup's WAN is down, so it cannot see a repair. After `retryAfterSec`
(default 900; `null` disables retries) the pin is lifted and the node
preempts again after `preemptDelay` to re-test; if the WAN is still bad it
yields again. During an ISP outage that hits both nodes, each retry moves
the VIP twice. Restarting keepalived also clears the pin. A master that
passes a check clears its own pin.

The default probe (ARP for the IPv4 default gateway) catches node-local
faults without depending on remote hosts. `targets` pings addresses
instead, in parallel, and also catches outages past the ISP gateway, which
usually hit both nodes alike. Point-to-point WANs such as PPPoE have no
gateway to ARP for; with no targets set, a default route on the WAN counts
as healthy, so set `targets` there.

There is one VRRP instance (on the LAN) and the WAN follows it through the
notify scripts, so no `vrrp_sync_group` is needed. keepalived in nixpkgs is
built without BFD, so `track_bfd` is not an option.

The VM test `vm-router-ha-wan-health` (with `preemptDelay = 10`) drops all
WAN traffic on the master with carrier up. The peer becomes master within
5 s (about 4 s in the VM), the pinned node stays backup past
`preemptDelay`, and it takes over again only after `retryAfterSec` plus
`preemptDelay`. With the ISP dark for both nodes, the pinned node ends up as
the one stable master. A mutation that drops the yield fails the 5 s bound.

## Abort Fence

The fence takes one node out of the VRRP election and keeps it out, for an
aborted migration, a node you no longer trust, or a peer that does not speak
VRRP (a static primary next to it would otherwise lose the gateway to it).

```sh
routerctl ha fence     # this node gives up MASTER and stays out
routerctl ha unfence   # it rejoins as BACKUP and follows preemptDelay
```

`fence` writes `/var/lib/router-ha/fenced`. While that file exists:

- a running keepalived goes to FAULT within about a second (the
  `router_ha_fence` track script has no weight, so a refusal is FAULT, never
  just a lower priority). It sends no adverts, so the peer takes over at
  once, without `preemptDelay`. keepalived keeps running.
- keepalived does not start (`ConditionPathExists`), so the node stays out
  after a reboot, even before any track script has run.
- `routerctl ha --pair` reports the pair not ready (`fenced`), and the HA
  metrics export `router_ha_fenced 1`.

`unfence` removes the file and queues keepalived's start without waiting
for it, since keepalived may first wait for the peer (`peerWaitSec`). The marker lives on
persistent storage on purpose: remove it only when the node may compete for
the gateway again.

Consumers can add their own refusal conditions with `fence.guards`:
executables that keepalived runs about once a second, alongside the marker
check. Each guard has its own 5 s deadline; while any exits non-zero or
overruns it, the node is in FAULT. Guards run one after another, so their
times add up only toward how quickly a refusal is noticed, never toward a
refusal. A guard takes effect from its first run, about a second after
keepalived starts; use the marker when a node must not elect itself even
briefly.

```nix
services.router-ha.fence.guards = [
  # Refuse while the old static primary still answers on its management address.
  (pkgs.writeShellScript "old-primary-gone" "! ${pkgs.iputils}/bin/ping -c1 -W1 192.168.100.98")
];
```

The fence condition is added as a list, so a consumer's own
`systemd.services.keepalived.unitConfig.ConditionPathExists` still applies
alongside it.

## Tested Lifecycle

The VM test `vm-router-ha-pair` runs two routers with `preemptDelay = 10`
and a stand-in unit in `masterOnlyUnits`, and checks after every
transition that exactly one node holds the VIP, the WAN and the unit
(sampled for 5 s). After a reboot it also checks that the node, booting as
BACKUP, never started the unit:

| Event on the MASTER | Measured in the VM |
|---|---|
| keepalived killed (SIGKILL) | peer is MASTER after about 4 s |
| LAN link down | node goes to FAULT, peer takes over |
| reboot | peer takes over; the node boots as BACKUP with its WAN down |
| recovery from any of the above | node waits `preemptDelay` as BACKUP, then takes everything back |
| reboot while the LAN hides the peer's adverts (stand-in for a port still learning) | node does not take over; once it hears the peer it starts as BACKUP and waits `preemptDelay` |
| power loss (no final RA) | LAN client's IPv6 follows the new MASTER through the virtual link-local within seconds |
| upstream dark, carrier up (`wan.healthCheck`, test `vm-router-ha-wan-health`) | peer is MASTER after about 4 s, despite `preemptDelay` |
| power loss with `conntrackSync` (test `vm-router-ha-conntrack-sync`) | a NATed, flowtable-offloaded TCP stream continues through the peer |
| `routerctl ha fence` (test `vm-router-ha-handover`) | node goes to FAULT and the peer is MASTER within seconds; keepalived keeps its PID |
| reboot while fenced | keepalived stays off (condition not met); the peer keeps MASTER past `preemptDelay` |
| `routerctl ha unfence` | keepalived starts; the node takes MASTER back after `preemptDelay` |
| a `fence.guards` entry fails, then passes | node goes to FAULT, then takes MASTER back after `preemptDelay` |

DNS zone ownership under `zoneReplication.ha` has its own VM test,
`vm-router-technitium-zone-ha`; see
[`router-technitium-automation.md`](./router-technitium-automation.md#following-vrrp-zonereplicationha).

## Gratuitous ARP and NA (`garp`)

On promotion keepalived sends gratuitous ARP (IPv4) and unsolicited
neighbour advertisements (IPv6) for the VIP, so clients, switches and
hypervisor bridges learn its new MAC. No arping or ndisc6 scripts are needed.
`services.router-ha.garp` exposes keepalived's per-instance settings; each is
`null` by default, which keeps keepalived's own default:

| Option | Keepalived keyword | Keepalived default |
|---|---|---|
| `masterRepeat` | `garp_master_repeat` | 5 messages per burst |
| `masterDelay` | `garp_master_delay` | second burst after 5 s (0 = none) |
| `lowerPrioRepeat` / `lowerPrioDelay` | `garp_lower_prio_*` | same as the master values |
| `masterRefresh` | `garp_master_refresh` | 0 (no periodic refresh) |
| `masterRefreshRepeat` | `garp_master_refresh_repeat` | 1 |

Measure before you tune. During a failover rehearsal, watch the VIP from a
client (`ping -D <vip>` and `ip neigh show <vip>`) and from the switch or
Proxmox bridge MAC table (`bridge fdb show | grep <vip-mac>`). Raise
`masterRepeat` if clients miss the first burst. Set `masterRefresh` (for
example 60) only if a switch or bridge ages out the VIP's entry while the
master is idle.



| Service area | Recommended starting policy | Why |
|---|---|---|
| `services.router-ha.wan` | promotion-aware | the active router should own WAN activity |
| LAN VIP | promotion-aware | clients need one stable gateway IP |
| DDNS updater | `router-ddns.ha.singleActiveOwner` | public identity should follow the active node |
| UPnP / NAT-PMP | `router-upnp.ha.singleActiveOwner` | mappings belong to the node holding the WAN |
| VRRP transport | multicast; `router-ha.unicastPeers` when the LAN drops VRRP multicast | a node that cannot hear its peer takes over after every start |
| Connection state | `router-ha.conntrackSync` over the management segment | without it, flows through NAT break on every failover and fail-back |
| IPv6 RAs on the LAN | `router-ha.routerAdvertisements.mode = "vrrp-owner"` | clients must not route IPv6 to a backup; the MASTER advertises from `virtualLinkLocal` so a dead MASTER leaves no stale route |
| Kea D2 | `router-kea.ddns.ha.mode` | updates must reach the zone primary |
| Chrony / `router-ntp` | shared on both nodes | standby time sync is operationally useful |
| Suricata / observability | often shared | passive visibility can stay useful on standby |
| DHCP / other LAN services | only promote after explicit testing | these are the easiest place to break clients |

## Values You Must Replace

At minimum, replace these values from the example:

- `10.10.10.1/24` with your shared LAN VIP and prefix
- `lan0` with your real LAN interface
- `wan0` with your real WAN interface
- `02:00:00:00:00:01` with your WAN-side cloned MAC if your ISP expects one
- `/run/secrets/router-vrrp-password` with the path your secret manager
  decrypts the shared VRRP password to (see below)
- `10.10.10.0/24` with your real LAN subnet

router-ha sets `KeepConfiguration=static` on the VRRP interface's
`.network` (`vrrpNetwork`, detected for router-networking). Without it a
networkd restart, for example during a deploy that changes network config,
deletes the VIP and the MASTER briefly fails over. If your LAN `.network` is
not managed by router-networking, set `vrrpNetwork` to its attribute name.

Evaluation fails until each of these services has an owner. See
[`router-ha-ownership.md`](./router-ha-ownership.md) for what each option does.
`singleActiveUnits` remains for your own units without a typed option.

## VRRP Authentication

`services.router-ha.vrrpPasswordFile` names a file holding the shared VRRP
password. It is loaded as a systemd credential by `router-ha-vrrp-secret`,
which renders `/run/router-ha/vrrp-secret.env` (mode 0600); keepalived
substitutes it into `/run/keepalived/keepalived.conf` at start. The password
never enters the Nix store. A restart of keepalived re-reads the file.

- Use the same file content on both nodes (agenix, sops-nix or clan vars).
- Give a runtime string path such as `"/run/agenix/router-vrrp-password"`.
  A Nix path literal (`./vrrp-password`) would copy the secret into the
  store, so evaluation rejects any path under `/nix/store`.
- Keepalived uses only the first 8 characters; the unit logs a note when the
  file is longer.
- Allowed characters: printable ASCII without whitespace, quotes, backslash,
  `$`, `#` or `!`. The unit fails (and keepalived does not start) otherwise.
- VRRPv2 `PASS` authentication travels in clear text. It prevents accidental
  cross-talk between VRRP groups on a shared segment; it does not stop an
  attacker on the LAN. Run VRRP only on a trusted link.

### Migrating from `vrrpPassword`

There is no default password any more, and exactly one of
`vrrpPasswordFile` or `vrrpPassword` must be set, or evaluation fails. A pair
where one node authenticates and the other does not elects two masters, so
this is deliberately not a silent change.

- If you relied on the old default `nix-router-ha`, write `nix-rout` (the
  first 8 characters, which is all keepalived ever used) to your secret file,
  set `vrrpPasswordFile` on both nodes, and deploy them. The wire format is
  unchanged, so the nodes keep agreeing during a rolling deploy. Rotate to a
  new value afterwards by updating the file on both nodes and restarting
  keepalived on each.
- `vrrpPassword = "..."` still works but prints a warning, because the value
  is written to the world-readable Nix store.

## Minimal Flake Layout

One practical structure is:

```nix
{
  inputs.router-optimized.url = "github:deepwatrcreatur/nix-router-optimized";

  outputs = { self, nixpkgs, router-optimized, ... }: {
    nixosConfigurations.router = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        router-optimized.nixosModules.router-ha
        router-optimized.nixosModules.router-ntp
        router-optimized.nixosModules.router-firewall
        (import ./router-ha-common.nix)
        {
          services.router-ha.role = "master";
          services.router-ha.priority = 100;
        }
      ];
    };

    nixosConfigurations.router-backup = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        router-optimized.nixosModules.router-ha
        router-optimized.nixosModules.router-ntp
        router-optimized.nixosModules.router-firewall
        (import ./router-ha-common.nix)
        {
          services.router-ha.role = "backup";
          services.router-ha.priority = 90;
        }
      ];
    };
  };
}
```

Then keep the shared HA settings in `router-ha-common.nix`.

## First Safe Test Plan

Do not start by switching both nodes.

1. build both nodes successfully
2. deploy to the backup node first
3. confirm the backup stays in `BACKUP` state
4. confirm shared services still behave as expected
5. only then test promotion behavior for the units you explicitly handed to
   `singleActiveUnits`

For risky live changes, use [`router-apply-safety.md`](./router-apply-safety.md).

## Split-Brain Partition Guard (`partitionGuard`)

If the LAN VRRP path fails while both routers remain healthy (for example, a
port or switch loop drops VRRP adverts), a backup node would otherwise promote
to `MASTER` and raise the WAN interface with the cloned MAC while the primary
still owns it.

Enable `services.router-ha.partitionGuard.enable = true` alongside
`services.router-ha.pairStatus.enable = true` on a separate management/sync
interface:

```nix
services.router-ha = {
  pairStatus = {
    enable = true;
    interface = "mgmt0";
    bindAddress = "192.168.100.2";
    peerAddress = "192.168.100.1";
  };
  partitionGuard = {
    enable = true;
    timeoutSec = 2;
  };
};
```

When enabled:
- Before raising WAN or starting `singleActiveUnits` on a `MASTER` transition,
  `notifyMasterScript` queries the peer's out-of-band `pairStatus` endpoint
  (`/v1/ha/role`, a fast tmpfs-only role endpoint that bypasses slow Kea/DNS/conntrackd collectors).
- If the peer still reports `vrrp.role == "master"`, the promoting node refuses
  takeover, writes `/run/router-ha/partition-guard`, logs a `daemon.err`
  `PARTITION GUARD` alert, exposes `vrrp.partition_guard_active = true` in
  `routerctl ha --json`, and holds keepalived in `FAULT` safe mode (VIP dropped,
  WAN down).
- Once VRRP adverts resume on `vrrpInterface` or the peer stops reporting
  `master`, the track script clears `/run/router-ha/partition-guard` and
  keepalived automatically returns to normal `BACKUP` / `MASTER` election.

## HA Event Timeline, WAN Quality Metrics, and Alert Rules

`router-ha` records structured JSON events to journald under
`SYSLOG_IDENTIFIER=router-ha-event` for every VRRP transition (including yield
reason such as `vrrp_election`, `handover_yield`, `wan_ipv4_loss`,
`wan_ipv6_loss`, `wan_health_loss`, or `keepalived_stop`), WAN health yield,
WAN IPv4 lease acquisition, IPv6 Prefix Delegation (`wan_pd`), and per-family
`forwarding_recovered` timestamps.

Inspect the timeline on either node with:

```bash
routerctl ha history
routerctl ha history --event wan_yield --json
routerctl ha history --since "1 hour ago" --limit 25
```

### Dual-Stack WAN Health Probing (`requireAllFamilies`)

When `services.router-ha.wan.healthCheck.targets` contains both IPv4 and IPv6
targets, each check records per-target RTT and packet loss in
`/run/router-ha/wan-probe.json`. Setting `requireAllFamilies = true` requires
at least one target in *each* configured address family to answer so IPv6-only
(or IPv4-only) upstream loss yields cleanly with reason `wan_ipv6_loss` (or
`wan_ipv4_loss`).

### Prometheus Metrics & `router-alerting` Rules

When `services.router-ha.pairStatus.enable = true`, `router-ha-pair-status`
serves Prometheus metrics at `GET /metrics` (using canonical names defined in
`modules/lib/ha-metrics.nix`), including `router_ha_vrrp_role`,
`router_ha_dual_master`, `router_ha_peer_reachable`, `router_ha_wan_pinned`,
`router_ha_partition_guard_active`, `router_ha_conntrack_sync_age_seconds`,
`router_ha_kea_partner_down`, `router_ha_vrrp_transitions_total`,
`router_ha_wan_probe_rtt_seconds`, `router_ha_wan_probe_loss_ratio`,
`router_ha_wan_lease_timestamp_seconds`, `router_ha_wan_pd_prefix_count`, and
`router_ha_forwarding_recovered_timestamp_seconds`.

When `services.router-alerting.enable = true` alongside `router-ha` (or with
`services.router-alerting.haRules.enable = true`), Prometheus automatically
loads alert rules for:

- `RouterHaDualMaster` (split-brain dual MASTER)
- `RouterHaPeerDown` (out-of-band `pairStatus` peer unreachable)
- `RouterHaWanPinned` (WAN health check pinned priority low)
- `RouterHaConntrackSyncStale` (conntrackd sync age exceeds `conntrackSyncStaleSec`)
- `RouterHaKeaPartnerDown` (Kea DHCPv4 HA in `partner-down` state)
- `RouterHaPartitionGuardActive` (partition guard latched FAULT safe mode)
- `RouterHaPreferredNodeServiceUnavailable` (a `preferred-node-only` service's preferred node is unreachable or its unit is inactive)

## Service HA Classification (`serviceClasses`)

Every service on an HA router pair falls into one of three explicit ownership
classes in `services.router-ha.serviceClasses`:

- `gateway-ha`: active/replicated on both nodes (`keepalived`, `conntrackd`,
  `kea-dhcp4`).
- `single-active`: runs only on the current VRRP `MASTER` (all
  `singleActiveUnits`, plus `router-ndp-proxy` when `singleActiveOwner` is
  enabled). Evaluation asserts that every unit in `singleActiveUnits` has a
  matching `single-active` classification.
- `preferred-node-only`: pinned to one specific node that owns local state
  such as a database or WireGuard private key (for example `pangolin` /
  `gerbil`). Must set `preferredNode` to the owning node's hostname.

```nix
services.router-ha.serviceClasses.pangolin = {
  haClass = "preferred-node-only";
  unit = "pangolin.service";
  preferredNode = "router1";
  description = "Pangolin/gerbil DB and WireGuard key on router1";
};
```

`routerctl ha --pair` reports every classified service's HA class and
availability across the pair. When a `preferred-node-only` service's preferred
node goes down, `routerctl ha --pair` flags `preferred_node_service_unavailable`,
`/metrics` sets `router_ha_preferred_node_service_up{service=...,preferred_node=...}`
to `0`, and `RouterHaPreferredNodeServiceUnavailable` fires.

## VPN Continuity Across Failover

`nix-router-optimized` does not synchronize live IPsec SAs or WireGuard
ephemeral Noise sessions between nodes. Instead, both VPN types recover
automatically after VRRP moves the VIP to the new `MASTER`, as measured in
`checks.x86_64-linux.vm-router-ha-vpn-failover` across an ungraceful `MASTER`
power cut (`router1.crash()`):

| Tunnel | HA Pattern | Measured Recovery (VM power cut) |
| --- | --- | --- |
| VRRP VIP (`10.0.10.1`) | Keepalived unicast VRRP (`advert_int = 1`) | `3.46s` |
| Route-based IPsec (`router-ipsec`) | `strongswan-swanctl.service` in `singleActiveUnits`, `local.address = VIP`, `initiate = true` | `5.85s` (IKEv2 + Child SA + ping) |
| WireGuard (`wg0`) | Shared static private key on both nodes, peer endpoint on VIP (`persistentKeepalive = 5`) | `~16.0s` (`32` lost 0.5s pings; Noise dead-peer re-handshake) |

- **IPsec:** Keep `strongswan-swanctl.service` in `services.router-ha.singleActiveUnits`
  (with `systemd.services.strongswan-swanctl.wantedBy = lib.mkForce [ ];`) so
  only the `MASTER` initiates IKEv2 from the VIP. On failover, the promoted
  node starts strongSwan and re-establishes the SA within seconds.
- **WireGuard:** Both nodes share the same private key and tunnel address, with
  peers targeting the VRRP VIP. Because ephemeral Noise session keys are not
  replicated, an unassisted peer experiences a ~15–18s pause until WireGuard's
  dead-peer timer triggers a fresh handshake with the new `MASTER`.

