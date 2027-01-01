# Router dashboard: health, clients, activity, charts, network map, leases, search, top talkers and banners

`services.router-dashboard` serves a local web console. This page covers the
two surfaces meant for a quick look: the health strip at the top of
Overview and the Clients page. The layout ideas come from MikroTik Manager's
dashboard; no code was taken from it (it is AGPL-licensed).

## Health summary

`GET /api/health/summary` feeds the strip. The page refreshes it every 30
seconds. Each figure is a link to the page or widget with the detail.

| Figure | Source | Links to |
|---|---|---|
| State | everything below | Services, or the gateway widget for WAN problems |
| WAN | the gateway-health probes (`gatewayHealth.targets`) | gateway widget |
| Active clients | `/api/clients`; trend: `sum(node_arp_entries)` over 24 h | Clients |
| Services | the monitored units (`services`) and `systemctl --failed` | Services |
| Alerts 24h | `ALERTS{alertstate="firing"}` series seen in 24 h | Prometheus `/alerts`, when a Prometheus link is configured |
| Availability | Prometheus `up{job="node"}`, 30 days | system-info widget |

The overall state:

- **red**: the default gateway does not answer ping, or none of the
  upstream targets does.
- **amber**: some upstream targets are down, a monitored unit is not
  `active`, systemd lists failed units, or Prometheus alerts are firing.
- **green**: none of the above.

A monitored unit that is `not-found` does not count: the default service
list names optional services. The headline shows the first reason (red
before amber); the tooltip lists them all.

Prometheus is optional. `prometheusUrl` defaults to the local Prometheus
when `services.prometheus` is enabled on the host, and to `null` otherwise.
Without it, the trend, alert and availability figures show as unavailable,
and the state is decided from the probes and units alone.

**Availability** is the share of 5-minute steps, over the last 30 days or
since Prometheus' oldest sample, in which Prometheus has a successful
`node` scrape:

```promql
count_over_time((max(up{job="node"}) == 1)[30d:5m])
min_over_time(timestamp(max(up{job="node"}))[30d:5m])
```

The figure comes from the router's own Prometheus. While the router is down
nothing is scraped, and those steps count as missing. Plain
`avg_over_time(up[30d])` would skip them and report 100%. The strip also
shows reboots in that window, from changes of `node_boot_time_seconds`.

The client trend counts ARP entries, so it includes the upstream gateway
and other non-client neighbours. It shows the shape over the day; the
count beside it is the precise figure.

## Clients

`GET /api/clients` returns one record per MAC address, joined from:

- DHCP leases: Technitium's lease API, else Kea's lease files, else the
  leases of systemd-networkd's own DHCP server (`services.router-dhcp`),
  read with `networkctl --json=short`;
- the kernel neighbour tables (`ip -4/-6 neigh`), which give presence and
  IPv6 addresses;
- declared reservations in the inventory export, which give the name.

The name is the inventory label; failing that, the lease hostname. With
neither, the table shows "No hostname". Each record has:

- **presence**: `online` for a confirmed neighbour entry (REACHABLE, DELAY,
  PROBE); `idle` for a STALE entry, meaning present but not confirmed
  recently; `offline` when the device appears only in a lease or a
  reservation.
- **vendor**: from the IEEE OUI list in nixpkgs `hwdata`, never fetched at
  runtime. A MAC with the locally administered bit set is reported as a
  randomised MAC, not looked up.
- **network**: the routed interface whose subnet holds the IPv4 address,
  or the interface the neighbour entry is on. A VLAN interface shows its ID.
- **first/last seen**: a background sampler records present MACs every
  60 seconds in `/var/lib/router-dashboard/clients-seen.json`, so the times
  cover hours when nobody had the page open. They start when the dashboard
  first ran with this feature. Entries unseen for 90 days are dropped.

The router's own interface MACs, and those listed in
`clients.hiddenMacAddresses`, are marked `router` or `infrastructure`. They
are hidden unless "router & infrastructure" is ticked.

Per-client traffic ("bytes today") is not shown: the router does not count
bytes per host yet.

## Activity feed

The Activity widget on Overview lists router events from the last 24 hours,
newest first. Severity buttons (E errors, W warnings, I info) filter the
list; the browser remembers the choice.

| Event | Severity | Journal source |
|---|---|---|
| Unit failed | E | PID 1, `MESSAGE_ID=d9b373ed55a64feb8242e02dbe79a49c` ("Failed with result") |
| Unit restarting | W | PID 1, `MESSAGE_ID=5eb03494b6584870a536b337290809b3` ("Scheduled restart job") |
| Link down / up | W / I | systemd-networkd "Lost carrier" / "Gained carrier" |
| VRRP now master / backup / fault | I / W / E | router-ha's `router-ha-event` lines, else keepalived "Entering … STATE" |
| WAN yield to the HA peer | E | `router-ha-event` `wan_yield` |
| WAN lease, prefix delegated, forwarding recovered | I | `router-ha-event` |
| fail2ban ban / unban | W / I | `fail2ban.service` "[jail] Ban address" |
| System configuration switched (deploy) | I | `nixos` "switching to system configuration" |
| New client | I | `router-dashboard-event`, written by the dashboard |

The browser asks `/api/events?hours=<1-168>&limit=<1-500>`. It cannot
choose journal matches: the server reads only the sources above, and any
other parameter gets HTTP 400. The dashboard user reads the journal through
the `systemd-journal` group.

- **HA events.** With `services.router-ha` enabled, VRRP transitions come
  from router-ha's structured events (with the reason) and keepalived's own
  lines are skipped, so each transition shows once.
- **Restart loops.** Restarts of one unit collapse into one line with the
  count and the time of the first. Each source group is scanned for its
  newest 1000 entries in the window, so a long loop's count stops there.
- **New clients.** The client sampler writes a `new_client` event the first
  time it sees a device's MAC. Its first sample after the seen store is
  empty (first start, or no state file) is a baseline, so existing devices
  are not reported as new. Router and infrastructure MACs are never
  reported.

## History charts

History charts show a metric over the last 1h, 6h, 24h or 7d. Each chart
has its own range buttons, and the browser remembers the choice per chart.

| Chart | Page | Source |
|---|---|---|
| Connected Clients | Clients | `sum(node_arp_entries)` |
| WAN Throughput History | Network | receive and transmit byte rates of the WAN interfaces, in bit/s |
| Gateway Latency | Network | blackbox ICMP `probe_duration_seconds` of successful probes only, per target; failed probes report their timeout as a duration, so they are left to the loss chart |
| Gateway Packet Loss | Network | `1 - probe_success` averaged per point, per target |

The browser asks `/api/charts?chart=<name>&range=<range>`. The server owns
every query, so a request can only pick a chart and a range by name; any
other parameter, chart or range is refused with HTTP 400. Prometheus itself
is never exposed.

| Range | Step | Points |
|---|---|---|
| 1h | 1 min | 61 |
| 6h | 5 min | 73 |
| 24h | 15 min | 97 |
| 7d | 1 h | 169 |

Each point averages a window of the step, or four scrape intervals if
that is longer, so `rate()` always has samples. The scrape interval comes
from `services.prometheus.globalConfig.scrape_interval` (default `1m`).

The WAN interfaces are the dashboard interfaces with role `wan`, when
there are any. They replace the `services.router-networking` WANs, so
listing a PPP or VLAN device there does not count the same traffic twice
with the device under it. With neither, the device of the IPv4 default
route is used.

The gateway charts need the blackbox exporter, which
`router.monitoring.blackbox` provides:

```nix
router.monitoring.blackbox = {
  enable = true;
  targets = [
    { name = "ISP gateway"; target = "198.51.100.1"; }
    { name = "Cloudflare"; target = "1.1.1.1"; }
  ];
};
```

Without it, those charts say what to enable. The live Gateway Health widget
does not need it: the dashboard pings its targets itself, but keeps no
history.

## Network map

The Network page can draw the physical network: which device hangs from
which switch port, and what is up right now. It appears once
`services.router-dashboard.topology.nodes` is set. The wiring is declared,
not discovered; only the state is live.

```nix
services.router-dashboard.topology = {
  observer = "router"; # the node that is this machine
  nodes = {
    internet = { kind = "internet"; address = "1.1.1.1"; };
    wan-switch = { kind = "switch"; managed = false; uplink.node = "internet"; };
    router = {
      kind = "router";
      uplink = { node = "wan-switch"; ownPort.name = "eth0"; };
    };
    core = {
      kind = "switch";
      address = "10.0.10.2";
      uplink = { node = "router"; parentPort.name = "eth1"; };
    };
    nas = {
      kind = "storage";
      address = "10.0.10.20";
      uplink = { node = "core"; parentPort = { name = "gi7"; ifIndex = 7; }; };
    };
  };
};
```

Each node has one `uplink`, the cable towards the internet. Cables beside
those, such as a second WAN leg, go in `extraLinks`. `confirmed = false`
marks a guess, which the map shows with a `?`.

Every 15 seconds the dashboard gathers:

| Signal | Source |
|---|---|
| Device answers | two pings to `address`, or an ARP entry the kernel just confirmed |
| Switch port has link | `ifOperStatus` in Prometheus, by `instance` = the switch's `address` and `ifIndex` |
| Router port has link | the kernel's carrier for the observer's port named `name` |

Set `macAddress` on a DHCP device to have it found at whatever IPv4
address it holds now; its details then show both addresses.

Port states are as old as the last SNMP scrape. They need the SNMP exporter's
`if_mib` module, scraped with the switch address as `instance`; without it
the map uses pings alone and says so.

| State | Meaning |
|---|---|
| up | it answers, or something behind it does |
| down | its cable has no link, or it missed two checks in a row |
| cut off | a failed device sits between it and the router |
| unknown | nothing to judge it by |

An unmanaged switch has no address, so it is judged by its cable and by
what is behind it. One answering device behind it proves it works. It
counts as down when its cable has no link, or when at least two devices
behind it are all silent. With a single silent device behind it, the device
itself is as likely to be off, so the switch stays unknown.

Limits: a cable moved to another port shows as the old port losing link until
the declaration is edited. A device that sleeps shows as down. "Since" times
start again when the dashboard restarts.

`/api/topology` returns the last sample and takes no parameters. A request
never triggers a probe.

## DHCP leases from router-dhcp

`services.router-dhcp` runs systemd-networkd's built-in DHCP server, which
keeps its leases in networkd rather than in a file the dashboard can read.
With router-dhcp enabled (`DASHBOARD_NETWORKD_DHCP=1`), the DHCP widget,
the inventory overlay and the Clients page read them from
`networkctl --json=short`. That calls networkd's varlink `Describe`
method, which any local user may call (the socket is mode 0666 and needs no
polkit check), so the dashboard user needs no extra rights.

Each interface with a DHCP server gives its bound leases (address, MAC,
hostname, expiry) and its static leases. A static lease the client has
taken shows once, as bound. A static lease nobody has taken shows in the
DHCP widget without an expiry, with the MAC taken from its client ID, but
it is not runtime evidence: the Clients page and the inventory overlay
ignore it, so a reserved host that never connected stays `reserved`. The
widget's provider is `networkd`, with one section per interface.

networkd's leases come last, after Technitium and Kea, and not at all when
the inventory declares a Kea scope, the same rule the DHCP widget follows.

## Global search

Ctrl+K (Cmd+K on macOS) focuses the search box in the top bar. Results
come up as you type, grouped by kind:

| Group | Matches on | Enter goes to |
|---|---|---|
| Clients | name, lease hostname, MAC, IPv4/IPv6, vendor, network | the Clients page, filtered to that client's row |
| Interfaces | device, label, role (dashboard and inventory interfaces) | the interface's widget on Network; an interface only the inventory knows (a VPN link, say) opens the inventory's Interfaces view |
| Services | name, systemd unit, status | the Services widget |
| Inventory | host label, hostname, IP, MAC; subnet label, CIDR, gateway | the Inventory page, filtered to that entry |
| Recent events | the last 24h of the activity feed | the Activity widget |
| Widgets | widget title, page name, widget id | that widget, on its page |

Every word typed must match. A label that starts with the query ranks
above one that only contains it, and that above a match in other fields.
Each group shows at most six results. Arrow keys move through the results,
Enter or a click opens one, and Escape clears the box. Opening an inventory
entry resets the Inventory widget's tab and status filter first, so an
earlier choice there cannot hide it. The jump scrolls instantly when the
browser asks for reduced motion.

The search runs in the browser over `/api/clients`, `/api/services/status`,
`/api/inventory` and `/api/events`. They are fetched when the box gains
focus, at most every 30 seconds. A source that is unavailable, such as
inventory when it is not exported, just adds no results.

## Top talkers

The Top talkers card on the Clients page ranks LAN hosts by the bytes they
sent and received over the last 24 hours. It is off by default:

```nix
services.router-dashboard.topTalkers = {
  enable = true;
  # interfaces = [ "br-lan" ];  # default: every non-WAN routed interface
  # maxHosts = 512;             # per direction
};
```

### How hosts are counted

`router-dashboard-accounting.service` loads an nftables table,
`netdev router-accounting`, with an ingress and an egress chain on each
LAN interface. A packet entering from the LAN adds to its source MAC's
upload count; a packet leaving to the LAN adds to its destination MAC's
download count. The counts live in two dynamic sets (`up` and `down`)
whose elements carry a counter and expire after two idle hours.

- **Why netdev hooks.** They run before the flowtable fast path, and on
  egress the fast path still transmits through the device. A counter in the
  forward chain would only see the first packets of an offloaded flow.
  `vm-router-dashboard-top-talkers` checks that an offloaded iperf3 flow is
  counted in full.
- **What is left out.** Frames to or from a multicast or broadcast MAC,
  and anything that is not IPv4 or IPv6 (ARP, for one), are skipped.
- **Traffic with the router counts.** A host's DNS queries, dashboard
  visits or transfers to a share on the router count like any other
  traffic. There is no reliable way to leave them out: hairpin NAT makes
  forwarded LAN-to-LAN packets look like the router's, and netdev ingress
  runs before conntrack could tell them apart.
- **By MAC, on the LAN side.** A host behind another router or a NAT counts
  as that router. A host on two LAN interfaces is one host.
- **Bounded.** Each set holds at most `maxHosts` hosts. Traffic of a host
  that finds the set full is added to `unattributed_up` or
  `unattributed_down`, and the card shows the total as "unattributed".
  The packet itself passes: a failed `update` only ends its rule.
  Nothing is exported to Prometheus, so the accounting adds no series.
- **Cost.** One set lookup and update per packet on the LAN interfaces,
  in both directions, including packets the flowtable offloads. That is
  extra work in the fast path; on a router that is CPU-bound at line rate,
  measure before turning it on.

### From counters to 24 hours

The dashboard reads the table every 60 s (`nft -j list table`; it already
holds `CAP_NET_ADMIN`) and adds the growth of each counter to hourly totals
in `/var/lib/router-dashboard/top-talkers.json`, which it writes every
5 minutes. Hours older than 24 are dropped. The file therefore holds at
most 25 hourly buckets of `maxHosts` hosts.

- The first read after the state file is created is a baseline: the
  counters hold traffic from an unknown span, so it is not ranked. The card
  says "since HH:MM" until 24 hours have been covered.
- A reloaded table has a new handle, and every count in it is new. Within
  one table, a counter lower than at the previous read means the host's
  element expired and came back; all of it is new too.
- Traffic while the dashboard is stopped is counted at its next read, in
  the hour of that read, as long as the table was not reloaded meanwhile.

Stopping the unit, or turning `topTalkers.enable` off, deletes the table.
`nftables.service` reloads flush the whole ruleset when it is managed by
`networking.nftables.ruleset` (router-firewall does). The accounting unit
is `PartOf` and `ReloadPropagatedFrom` nftables, so it loads the table
again; counts restart from zero, and the 24h totals carry on.

`/api/top-talkers?limit=10&hours=24` takes `limit` 1–100 and `hours`
1–24. Hosts are named from the Clients data (hostname, first IPv4 and
network).

## Attention banners

Banners above every page name conditions the operator has to act on, which
a quiet dashboard would otherwise hide. They come from `/api/attention`,
polled every minute, most severe first:

| Banner | Shown when | Severity |
| --- | --- | --- |
| Reboot needed | `/run/current-system`'s `kernel`, `initrd` or `kernel-modules` is not the booted generation's (`/run/booted-system`) | warning |
| Disk *path* is N% full | a filesystem in `attention.diskPaths` is at or above `diskThresholdPercent` | warning; critical from 98% |
| HA pair needs attention | router-ha is on and a `RouterHa*` Prometheus alert is firing (peer down, sync stale, dual MASTER, ...) | critical |
| HA alert state unknown | router-ha is on and Prometheus did not answer the alert query | warning |
| Certificate expires in N days / expired / unreadable | a file in `attention.certificateFiles` expires within `certificateWarningDays`, has expired, or cannot be read | warning; critical once expired |

```nix
services.router-dashboard.attention = {
  # diskPaths = [ "/" "/var" "/nix" ];   # default
  # diskThresholdPercent = 90;           # default
  certificateFiles = [ "/var/lib/acme/router.example.net/cert.pem" ];
  # certificateWarningDays = 14;         # default
};
```

- **Disk.** Used space is counted as `df` does: blocks reserved for root
  are neither used nor free. Paths on one filesystem are reported once, and
  a missing path is skipped. The default covers `/var`: when it fills,
  Kea can no longer write leases.
- **HA.** The banner reuses the alert rules of
  `services.router-alerting.haRules`, so it needs the router's Prometheus
  (`prometheusUrl`) and those rules. If Prometheus does not answer, an
  "HA alert state unknown" warning takes the HA banner's place, since no
  banner would otherwise read as a healthy pair.
- **Certificates.** Read with `openssl x509 -enddate`. The dashboard runs as
  `router-dashboard`, so the file must be readable by it (for ACME, add the
  user to the certificate's group). Caddy's own certificates are not read:
  they live in Caddy's private state directory and Caddy renews them itself.
- **Dismissing.** Dismiss hides a banner in this browser for 24 hours, or
  until the condition changes: a newer generation, a renewed certificate
  or another set of HA alerts is a new banner. An unchanged set of banners
  is not redrawn at each poll, so a focused Dismiss button keeps focus.

### Poll health footer

The sidebar footer says whether the dashboard's own polls are answering, so
a widget that stopped updating is not mistaken for a quiet network. Every
poll goes through `pollJSON` (`js/poll-health.js`), which keeps the last
result per endpoint (the path without its query string). A poll has
answered only once its JSON body has been parsed:

- **All polls healthy** (green) when every endpoint's last poll succeeded.
- **Amber**, naming the endpoint, when its last poll failed (an HTTP error
  no connection, or a body that did not parse) or its oldest open request
  has been waiting for over 30 s (stale). Widgets sharing an endpoint
  overlap their polls; a finished one does not keep the endpoint stale.
  The tooltip lists every failing endpoint and its error.
- An endpoint nothing has polled for 5 minutes is forgotten.

On-demand requests (search, service control, logs) are not polls and are
not counted.

## Checks

- `router-dashboard-health-clients-unit-tests`: state rules, the client
  join, vendor lookup, the seen store and the Prometheus figures, on fixture
  data.
- `router-dashboard-health-clients-unit-tests` also runs `test_events.py`:
  every event type parsed from fixture journal entries, the source
  allowlist, restart collapsing, the new-client baseline and the journal
  write.
- `router-dashboard-health-clients-unit-tests` also runs
  `test_networkd_leases.py`: networkd's lease JSON (systemd 259 shape),
  static and bound leases, and networkctl failures.
- `router-dashboard-networkd-dhcp-eval`: router-dhcp turns the networkd
  lease reader on.
- `vm-router-dashboard-networkd-leases`: a router on router-dhcp and a DHCP
  client; the DHCP widget and the Clients page show the client's lease and
  hostname, and the static lease.
- `router-dashboard-activity-eval`: the HA flag, the journal group and the
  widget reach the page.
- `router-dashboard-health-clients-unit-tests` also runs `test_charts.py`:
  the fixed chart queries, ranges, rejected parameters and Prometheus
  failures.
- `router-dashboard-charts-eval`: WAN devices, scrape interval and the
  chart widget reach the page.
- `router-dashboard-health-clients-unit-tests` also runs `test_topology.py`:
  the up, down, cut-off and unknown rules, unmanaged switches, the repeat
  rule for missed pings, and reading ports from Prometheus.
- `router-dashboard-topology-eval` and
  `router-dashboard-topology-invalid-eval`: the declaration reaches the
  server, and loops, unknown nodes or a missing observer fail the build.
- `router-dashboard-top-talkers-unit-tests`: the nft JSON parser, counter
  restarts and expiry, the baseline, hourly buckets, the state file and the
  ranking.
- `router-dashboard-top-talkers-eval`, `-interfaces-eval` and `-off-eval`:
  the LAN interfaces (never the WAN), the nftables reload link, the
  environment and the card; nothing is loaded while the option is off.
- `vm-router-dashboard-top-talkers`: a LAN client sends 40 MB and receives
  60 MB through the router's flowtable to an iperf3 peer on the WAN. The
  flow is seen offloaded, the client's MAC is counted for all of it and
  for pings from the router, broadcast and multicast are not, and the API
  ranks the client first. A reload of
  nftables brings the table back and the totals keep growing.
- `router-dashboard-attention-unit-tests`: each banner rule on fixtures
  (generations, `statvfs` figures, expiry dates, HA alert names) and, with
  Node, the poll-health states, the footer and banner dismissal.
- `router-dashboard-attention-eval`: the defaults, the certificate files in
  `ReadOnlyPaths`, and the script order that puts every poll through
  `pollJSON`.
- `vm-router-dashboard-attention`: a booted generation with another kernel asks
  for a reboot, a filling tmpfs warns once and then turns critical, and a
  certificate three days from expiry warns while a year-long one is quiet.
- `router-dashboard-health-clients-eval`: the environment, state directory
  and static assets the page needs.
- `router-dashboard-global-search-unit-tests`: matching, ranking, grouping
  and the jump target of every result kind, with Node.
- `router-dashboard-global-search-eval`: script order and the widgets' jump
  hooks.
- `vm-router-dashboard-health`: a router VM with Prometheus and a DHCP
  client. It checks the summary and the client list with real data, then
  turns the state amber (stopped unit) and red (gateway gone). On the
  way it reads the network map before and after the gateway goes away, and every chart from Prometheus with a blackbox probe, and
  checks the 7d range and the rejected parameters. Last, it fails a unit
  and takes a LAN link down, and both appear in the activity feed.
