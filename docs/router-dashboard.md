# Router dashboard: health strip, Clients page, activity feed and history charts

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

- DHCP leases (Kea lease files, or Technitium's lease API);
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

## Checks

- `router-dashboard-health-clients-unit-tests`: state rules, the client
  join, vendor lookup, the seen store and the Prometheus figures, on fixture
  data.
- `router-dashboard-health-clients-unit-tests` also runs `test_events.py`:
  every event type parsed from fixture journal entries, the source
  allowlist, restart collapsing, the new-client baseline and the journal
  write.
- `router-dashboard-activity-eval`: the HA flag, the journal group and the
  widget reach the page.
- `router-dashboard-health-clients-unit-tests` also runs `test_charts.py`:
  the fixed chart queries, ranges, rejected parameters and Prometheus
  failures.
- `router-dashboard-charts-eval`: WAN devices, scrape interval and the
  chart widget reach the page.
- `router-dashboard-health-clients-eval`: the environment, state directory
  and static assets the page needs.
- `vm-router-dashboard-health`: a router VM with Prometheus and a DHCP
  client. It checks the summary and the client list with real data, then
  turns the state amber (stopped unit) and red (gateway gone). On the
  way it reads every chart from Prometheus with a blackbox probe, and
  checks the 7d range and the rejected parameters. Last, it fails a unit
  and takes a LAN link down, and both appear in the activity feed.
