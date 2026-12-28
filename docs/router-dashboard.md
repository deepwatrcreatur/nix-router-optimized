# Router dashboard: health strip and Clients page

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

## Checks

- `router-dashboard-health-clients-unit-tests`: state rules, the client
  join, vendor lookup, the seen store and the Prometheus figures, on fixture
  data.
- `router-dashboard-health-clients-eval`: the environment, state directory
  and static assets the page needs.
- `vm-router-dashboard-health`: a router VM with Prometheus and a DHCP
  client. It checks the summary and the client list with real data, then
  turns the state amber (stopped unit) and red (gateway gone).
