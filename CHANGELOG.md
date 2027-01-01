# Changelog

Notable changes to `nix-router-optimized`. Each release has full notes under
[`docs/releases/`](docs/releases/) and a matching
[GitHub release](https://github.com/deepwatrcreatur/nix-router-optimized/releases).
Versions are `0.x`: a minor release may change options, with each change listed
here (see [`docs/STABILITY.md`](docs/STABILITY.md)).

## Unreleased

### Added

- Attention banners above every dashboard page: reboot needed (booted
  kernel, initrd or modules differ from the current generation), a disk
  above `attention.diskThresholdPercent`, firing router-ha alerts and
  certificates in `attention.certificateFiles` near expiry. Dismissing one
  snoozes it for a day or until the condition changes. A sidebar footer
  says whether every API poll is answering, or which endpoint is failing
  or stale. Docs: `docs/router-dashboard.md#attention-banners`. Checks:
  `router-dashboard-attention-{unit-tests,eval}` and
  `vm-router-dashboard-attention`.
- Top talkers on the dashboard's Clients page: LAN hosts ranked by bytes
  over 24h, counted by MAC in a `netdev` nftables table that also sees
  flowtable-offloaded flows. Opt-in with
  `services.router-dashboard.topTalkers.enable`; bounded by `maxHosts`, with
  the rest shown as unattributed, and nothing exported to Prometheus.
  Docs: `docs/router-dashboard.md#top-talkers`. Checks:
  `router-dashboard-top-talkers-{unit-tests,eval,interfaces-eval,off-eval}`
  and `vm-router-dashboard-top-talkers`.
- Network map on the dashboard's Network page: the wiring declared in
  `services.router-dashboard.topology.{observer,nodes,extraLinks}`, with live
  state from pings, SNMP port status in Prometheus and the router's own
  carriers. Unmanaged switches are inferred from what is behind them, and
  devices behind a failed one show as cut off. Off until nodes are declared.
  Docs: `docs/router-dashboard.md#network-map`. Checks:
  `router-dashboard-topology-eval`, `router-dashboard-topology-invalid-eval`,
  `test_topology.py` and `vm-router-dashboard-health`.
- Disk retention for flow and IDS logs (on by default). ulogd's flow log was
  never rotated, and EveBox's SQLite store had no size cap; together they
  filled a router's `/` (134 GiB `flow.log`, 50 GiB `events.sqlite`) and Kea
  could no longer write leases. New options:
  `services.router-observability.ulogdLogRotate.{enable,maxSize,rotate}`
  (default: daily or 500M, 7 files kept, ulogd reloaded after rotation) and
  `services.router-network-security.suricata.evebox.{retentionDays,retentionSize}`
  (default 7 days and `"10GB"`, passed to EveBox as a generated `--config`).
  Existing EveBox databases above 10 GB are trimmed on the next start; set
  `retentionSize = null` to keep the old behaviour. Docs: `docs/MODULES.md`
  (`router-observability`), `docs/router-network-security.md#evebox`. Checks:
  `router-observability-ulogd-logrotate-eval` (plus `-json`, `-disabled`,
  `-no-ulogd`) and `router-network-security-suricata-evebox-retention`.
- Inspection profiles: `services.router-network-security.suricata.profiles`
  names a `router-zones` zone pair that Suricata inspects, alert-only. Capture
  narrows to the profile zones, local `alert` rules load next to the main rule
  set, and the profile interfaces are kept out of the flowtable through the
  new `services.router-firewall.flowtable.excludeInterfaces`, so offload
  cannot hide an old flow from inspection. Inline blocking is not supported.
  Docs: `docs/router-network-security.md#inspection-profiles`. Checks:
  `router-network-security-profiles-eval`,
  `router-network-security-profiles-flowtable-script-eval`, four
  `router-network-security-profiles-*-fails-eval`, and
  `vm-router-inspection-profiles` (before and after a failover; bead
  `router-h99`).
- Abort fence for `router-ha`: `routerctl ha fence` writes
  `/var/lib/router-ha/fenced`, which sends a running keepalived to FAULT
  within a second (the peer takes over without `preemptDelay`) and keeps
  keepalived from starting after a reboot; `routerctl ha unfence` rejoins.
  New option `services.router-ha.fence.guards` adds consumer executables
  that refuse promotion while they fail. `routerctl ha --pair` reports a
  fenced node as not ready (`fenced`), and the HA metrics add
  `router_ha_fenced`. Checks: `router-ha-fence-eval`,
  `router-ha-fence-relative-guard-fails-eval`,
  `router-ha-fence-scripts-build`, `router-ha-fence-unit`, and four new
  subtests in `vm-router-ha-handover` (bead `router-4gf`).
- New module `router-standby` (`services.router-standby`, in the default
  module set): cold-standby guards. The WAN networks are held down with no
  DHCP client and no RAs accepted, listed `units` are removed from boot, and
  evaluation fails if the standby would compete with the primary (router-ha,
  Kea, DHCP, DDNS, UPnP, PPPoE, mDNS, or a network sending RAs, serving DHCP
  or requesting prefix delegation). Promotion is a specialisation without
  it. Docs: `docs/router-standby.md`. Checks: `router-standby-eval`, six
  `router-standby-*-fails-eval`, and `vm-router-standby` (bead
  `router-4gf`).
- `tests/nixos-eval.nix`: `mkNixosAssertionFailureCheck`, a failure check
  that passes only when the named assertion fails, so a broken test
  configuration cannot pass as the expected failure.
- `services.router-ha.masterOnlyUnits`: consumer units that run on the VRRP
  MASTER only. router-ha starts and stops them on transitions, as with
  `singleActiveUnits`, and also removes them from boot, so a node booting as
  BACKUP never starts them. Evaluation fails for a unit no module defines.
  Checks: `router-ha-master-only-units-eval`,
  `router-ha-master-only-undefined-unit-fails-eval`,
  `router-ha-master-only-target-fails-eval`, and `vm-router-ha-pair`, whose
  stand-in unit now uses it (bead `router-4gf`).

### Internal

- New `modules/lib/shell.nix`: `writeCheckedShellScript` builds the same file
  as `pkgs.writeShellScript` but fails the build on any `shellcheck` finding.
  `router-ha` uses it for all its scripts. Other modules follow
  (bead `router-zh9`). Findings that depend on the generated configuration
  (SC2034, SC2043, SC2050, SC2157, SC2193, SC2194, SC2329) are skipped so a
  user's configuration cannot fail where the tests pass. New checks:
  `shell-lib-checked-script`, and `router-ha-scripts-build`, which builds
  every router-ha script (eval checks never build them).
- `router-technitium` uses `writeCheckedShellScript` for its ten script
  builders. New checks `router-technitium-scripts-build` and
  `router-technitium-zone-ha-scripts-build` build all of them.
- The remaining modules with generated scripts use it too: dns-blocklists,
  monitoring, router-ddns, router-homelab, router-ipsec, router-kea,
  router-multicast, router-network-security, router-ntopng and
  router-pangolin. `tests/scripts-build.nix` builds their units. No module
  uses `pkgs.writeShellScript` any more.

### Fixed

- The router-firewall flowtable now comes back after an nftables reload or
  restart (a `nixos-rebuild switch` that changes the ruleset, or `systemctl
  reload nftables`). The ruleset's `flush ruleset` dropped it, and
  `router-firewall-flowtable` stayed active, so offload stopped silently until
  the next boot. The unit now follows nftables' reloads and restarts. Checks:
  `router-firewall-flowtable-filters-missing-interfaces-eval` and
  `vm-router-firewall-flowtable-reload`.
- `conntrackd-sync-heartbeat` now reads conntrackd's received-packet count. It
  looked for `packets recv` where conntrackd prints `Pckts recv`, so
  `RouterHaConntrackSyncStale` fired on every healthy pair. The
  `vm-router-ha-conntrack-sync` check now covers it.
- `technitium-sync-static-hosts` prunes stale records before adding the
  configured ones. A name that changed type between rebuilds (a retired
  host's `A` record turned into another host's alias, or back) failed the
  sync, because Technitium refuses a `CNAME` beside any other record; on a
  deploy-rs router that rolled the whole deploy back. New VM check:
  `vm-router-technitium-static-hosts`.

- `services.router-technitium.rfc2136`: the default update security policy
  now allows type `ANY` (`<key>|*.<zone>|ANY`). Kea D2 deletes names with
  type-ANY updates, and Technitium refused them under the old default
  (`A,AAAA,DHCID` and `PTR,DHCID`). Every released or expired lease kept its
  PTR and DHCID records. Records orphaned before the fix stay; see
  [`docs/router-technitium-automation.md`](docs/router-technitium-automation.md#dynamic-dns-updates).
  An explicit `updateSecurityPolicies` list for a D2 zone must include `ANY`.
  New check: `vm-router-technitium-ddns`.

## v0.11.0 (2026-11-28)

Everything merged to `main` since v0.10.0 (2026-04-24). Release notes:
[`docs/releases/v0.11.0.md`](docs/releases/v0.11.0.md).

### Breaking

- `services.router-ha.vrrpPassword` no longer defaults to `"nix-router-ha"`, which ended up in
  the world-readable Nix store. Set `vrrpPasswordFile` (preferred) or `vrrpPassword`; exactly
  one is required. Use the same value on both nodes, or the pair elects two masters. (#153)
- `services.router-ha.keaSync` is retired and only warns. It opened TCP 8000 on every
  interface and configured nothing. Kea HA is configured under `services.router-kea.dhcp4.ha`,
  and its port is now open to the peer only. (#156)
- Routed interfaces default `IPv6AcceptRA` to false.
- `dns-zone` writes an SSH client entry only for static hosts with `ssh = true`; before, every
  static host (cameras, access points, the apex) got one. (#181)

### Added

- **HA:**
  - WAN health-check handover (`wan.healthCheck`);
  - shared DUID so the delegated prefix survives failover;
  - typed single-active ownership for RAs, DDNS, UPnP and Kea D2;
  - ordered transitions through `notify_fifo`;
  - `peerWaitSec`;
  - IPv6 RAs from a virtual link-local;
  - VRRP unicast peers for LANs that drop VRRP multicast;
  - Kea `dhcp4.ha.mode = "hot-standby"`;
  - Technitium zone replication that follows VRRP;
  - connection-state sync with conntrackd (`conntrackSync`): FTFW over unicast UDP, committed
    before the WAN comes up, flowtable-offloaded flows included, resync requests repeated
    while the sync link settles, the WAN kept through carrier loss until the health-check
    handover, and liberal TCP window tracking. (#202, #204, #206, #207)
- **New modules:**
  - `router-dhcp-relay` (option 82);
  - `router-multicast` (IGMP proxy for IPTV);
  - `router-ipsec` (route-based, XFRM interfaces);
  - `router-alerting` (ntfy, email, webhooks);
  - `router-pangolin`, `router-twingate` and `router-cloudflare-warp`;
  - `router-clat` with a Tayga backend.
- **Operations:**
  - `router-apply`, a commit-confirm style switch with auto-revert;
  - `routerctl` subcommands for HA, leases, DNS and routes;
  - a Router Hardware Grafana dashboard with NIC and SFP sensors;
  - `*File` secret options so modules work without agenix;
  - `router-security-hardened`: configurable `rp_filter` (loose for VRRP and multi-WAN) and a
    configurable module blacklist. (#191)
- **Dashboard:**
  - authenticated service control;
  - inventory and reservation views;
  - light theme;
  - configurable gateway-health targets (`gatewayHealth.targets`).
- **Tests:** a multi-node QEMU harness and 15 VM tests, including HA pair failover, Kea HA,
  connection-state sync (power loss, fail-back, keepalived stop, WAN cable pull), DHCP relay,
  IPsec, multicast and IPv6 downstream. The HA tests are mutation-checked.

### Docs

- CHANGELOG, a stability policy ([`docs/STABILITY.md`](docs/STABILITY.md)), a README quickstart
  with an eval check of its default module set, and GitHub releases for the earlier tags. (#201)
- HA prior art for one dynamic WAN address (#184), the ecosystem comparison with OPNsense and
  VyOS (revisions 5 and 6, #199, #203), and a guide section on switches between the routers.

### Fixed

- HA WAN DHCP clients never send RELEASE on demotion. (#189)
- `tailscaled-autoconnect` retries after a start timeout. (#192)
- Pangolin's gerbil is pinned to 1.5.2 or later, so stopping it no longer panics. (#198)
- `dns-zone` no longer touches Secondary zones or zones owned by VRRP. (#188)
- inadyn waits for the WAN's default route after a VRRP promotion instead of hanging until
  demotion killed it and left a failed unit. (#204)
- Pangolin 1.24's AI gateway no longer collides with `internal_port`. (#183)
- `router-observability`: `enableVector` follows the ulogd output plugin, so Vector is not
  reported enabled when it can never start. (#177)
- Monitoring ships its built-in alert rules as `ruleFiles`. (#172)

[`docs/releases/v0.7.0.md`](docs/releases/v0.7.0.md) was written on 2026-04-26 for a
v0.7.0 that was never tagged. It describes features that are part of this section.

## Releases

| Version | Date | Notes |
| :--- | :--- | :--- |
| v0.11.0 | 2026-11-28 | [Router HA proven on hardware: VRRP pair, connection-state sync, 15 VM tests](docs/releases/v0.11.0.md) |
| v0.10.0 | 2026-04-24 | [Kea HA local address, lease commands, `outboundInterface`](docs/releases/v0.10.0.md) |
| v0.6.0 | 2026-03-14 | [Declarative Technitium blocklists](docs/releases/v0.6.0.md) |
| v0.5.0 | 2026-03-14 | [Dashboard phase 5, threaded backend, monitoring fixes](docs/releases/v0.5.0.md) |
| v0.9.0 | 2026-03-12 | External DNS zone configuration (`dns-zone` module) |
| v0.8 | 2026-03-12 | Arbitrary interface configuration and interface roles (WAN, LAN, OPT, MGMT) |

The early tags are out of order: v0.8 and v0.9.0 were tagged on 2026-03-12 at commits that
come before v0.5.0. Versions from v0.10.0 onwards increase with history.
