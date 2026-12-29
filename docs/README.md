# Repository Documentation

This directory contains operator guides, support-boundary notes, implementation
status docs, archived discussions, and agent-facing work items for
`nix-router-optimized`.

Start with the smallest document that matches your question instead of guessing
from module names alone.

## Start Here By Topic

### Core References & Guides

- [`MODULES.md`](./MODULES.md) — exhaustive reference for all 38+ router modules
- [`RECIPES.md`](./RECIPES.md) — copyable configuration recipes (PPPoE, Caddy, Technitium, storage)
- [`router-hardware-monitoring.md`](./router-hardware-monitoring.md) — the
  "Router Hardware" Grafana dashboard: CPU/board, NIC chip and SFP
  temperatures and optical power over time
- [`routerctl.md`](./routerctl.md) — the operational CLI: status, firewall
  explain/trace, and `ha`, `leases`, `dns`, `routes` with a stable JSON contract
- [`PERFORMANCE-TUNING.md`](./PERFORMANCE-TUNING.md) — FastTrack flowtable, NIC offloads, CAKE SQM, and multi-queue IRQ affinity
- [`index.html`](./index.html) — interactive documentation portal and SVG network topology maps for GitHub Pages

### Deployment shapes

- [`router-single-router-guide.md`](./router-single-router-guide.md) — copyable
  starting point for one router with one WAN and one LAN
- [`router-ha-pair-guide.md`](./router-ha-pair-guide.md) — copyable two-node
  VRRP pair starting point for flake consumers

### Architecture and ecosystem research

- [`router-standby.md`](./router-standby.md) — cold standby: WAN held down
  and exclusive services refused until an operator promotes the router
- [`ECOSYSTEM-RESEARCH-AND-IMPROVEMENT-PLAN.md`](./ECOSYSTEM-RESEARCH-AND-IMPROVEMENT-PLAN.md) —
  comparative analysis of NixOS and open-source router implementations, real-world
  homelab consumer invariants (`router` and `elitedesk`), secrets architecture, and phased roadmap.
  **§0 (revision 2, 2026-11-19) is the authoritative project state and priorities**;
  see [discussion 21](./discussions/21-ecosystem-plan-review.md)
- [`FREEBSD-OPNSENSE-COMPARISON.md`](./FREEBSD-OPNSENSE-COMPARISON.md) —
  detailed technical comparison between the Linux/NixOS declarative stack and
  FreeBSD/OPNsense (CARP vs VRRP, pfsync vs conntrackd, pf vs FastTrack/XDP)
- [`VYOS-FEATURE-PARITY-PLAN.md`](./VYOS-FEATURE-PARITY-PLAN.md) —
  comparison with VyOS 1.4/1.5 and the gap list (HA hardening, commit-confirm style
  rollback, `routerctl`, DHCP relay, multicast, IPsec). Revision 2 (2026-11-20) applies
  [discussion 22](./discussions/22-vyos-parity-plan-review.md)

### IPv6 and translation

- [`router-ipv6-downstream.md`](./router-ipv6-downstream.md) — how segments get
  IPv6 (SLAAC from the ISP delegation) and why there is no DHCPv6 server
- [`router-ipv6-approach-guide.md`](./router-ipv6-approach-guide.md) — first stop
  for choosing among native IPv6, multi-prefix/PvD, NPTv6, NAT64/DNS64, CLAT,
  and NDP proxy approaches
- [`ipv6-multiwan-guide.md`](./ipv6-multiwan-guide.md) — decision ladder for
  IPv6 multi-uplink design
- [`IPV6-PVD.md`](./IPV6-PVD.md) — Provisioning Domains / native multi-prefix
  signaling
- [`router-nat64-dns64.md`](./router-nat64-dns64.md) — current NAT64 + DNS64
  usage and caveats
- [`DECLARATIVE_CLAT.md`](./DECLARATIVE_CLAT.md) — current experimental CLAT
  boundary
- [`router-ndp-proxy.md`](./router-ndp-proxy.md) — NDP proxy support boundary,
  module usage, static-path guidance, and verification steps
- [`router-translation-backends.md`](./router-translation-backends.md) —
  backend-boundary note for Tayga now and possible future Jool work

### HA and ownership boundaries

- [`router-ha-ownership.md`](./router-ha-ownership.md) — active-owner and shared
  capability boundary
- [`router-ha-prior-art.md`](./router-ha-prior-art.md) — how other HA routers
  share one dynamic WAN address, and the design decisions taken from them
- [`router-ha-lab-plan.md`](./router-ha-lab-plan.md) — staged plan for a safe
  isolated `systemd-nspawn` HA lab
- [`router-dhcp-single-active.md`](./router-dhcp-single-active.md) — why the
  current reference DHCP posture is single-active with manual promotion
- [`router-kea-ha-reentry-gate.md`](./router-kea-ha-reentry-gate.md) — evidence
  gate for any future Kea HA re-entry

### DHCP

- [`router-dhcp-relay.md`](./router-dhcp-relay.md) — relaying a segment to a
  central DHCP server, with option 82

### Multicast

- [`router-multicast.md`](./router-multicast.md) — IGMP proxy for IPTV, with
  firewall and rp_filter handling and IGMPv3/quickleave limits

### VPN

- [`router-ipsec.md`](./router-ipsec.md) — route-based IPsec with XFRM
  interfaces, BGP over the tunnel, failover and flowtable notes

### Service/module selection

- [`DHCP_SELECTION.md`](./DHCP_SELECTION.md) — DHCP backend choice guide
- [`router-mwan.md`](./router-mwan.md) — multi-WAN failover boundary
- [`router-bgp.md`](./router-bgp.md) — current BGP support boundary
- [`router-zones.md`](./router-zones.md) — zone/isolation model
- [`router-security-hardened.md`](./router-security-hardened.md) — hardening
  surface, including Geo-IP, WAN egress bogon blocking, and MAC controls
- [`router-network-security.md`](./router-network-security.md) — bounded
  Suricata/Snort/Zeek sensor wrapper options for flake consumers
- [`router-pangolin.md`](./router-pangolin.md) — Pangolin wrapper, the files
  it manages, and why `/etc/pangolin` is created outside the sandboxed unit
- [`router-technitium-automation.md`](./router-technitium-automation.md) —
  Technitium API token sources, sync units, record pruning, and how to verify
  that automation actually applied
- [`router-runtime-credential-discipline.md`](./router-runtime-credential-discipline.md) —
  credential-passing audit and runtime-file boundary
- [`router-security-validation.md`](./router-security-validation.md) —
  post-change router-local, LAN-side, and WAN-side security validation runbook
- [`router-apply-safety.md`](./router-apply-safety.md) — manual pre-change,
  post-change, and rollback procedure for risky router updates
- [`router-degraded-status-boundary.md`](./router-degraded-status-boundary.md) —
  decision note on why `router-diag` is the current degraded-mode fallback

### Contributor and maintainer docs

- [`module-authoring.md`](./module-authoring.md) — how to add new modules to the
  flake
- [`router-ci-check-surface-audit.md`](./router-ci-check-surface-audit.md) —
  check-surface / CI boundary
- [`router-nix-ci-baseline.md`](./router-nix-ci-baseline.md) — Nix CI baseline
  notes
- [`troubleshooting.md`](./troubleshooting.md) — operator troubleshooting notes

### Dashboard docs

- [`router-dashboard.md`](./router-dashboard.md) — Network map, Overview health strip,
- [`router-dashboard.md`](./router-dashboard.md) — Network map, Overview health strip,
  Clients page, activity feed, history charts, networkd DHCP leases, search
  and top talkers: what each figure means and where it comes from
- [`IMPLEMENTATION-STATUS.md`](./IMPLEMENTATION-STATUS.md) — dashboard/status
  implementation snapshot
- [`DASHBOARD-ENHANCEMENT-PLAN.md`](./DASHBOARD-ENHANCEMENT-PLAN.md) — dashboard
  plan
- [`DASHBOARD-ARCHITECTURE.md`](./DASHBOARD-ARCHITECTURE.md) — dashboard
  architecture details
- [`DASHBOARD_SERVICE_CONTROL.md`](./DASHBOARD_SERVICE_CONTROL.md) — dashboard
  mutation boundary
- [`CURRENT-STATE.md`](./CURRENT-STATE.md) — older dashboard-state analysis
- [`OPNSENSE-RESEARCH.md`](./OPNSENSE-RESEARCH.md) — dashboard/product research

### History and execution

- [`discussions/`](./discussions/) — archived design/support-boundary
  discussions
- [`work-items/`](./work-items/) — active and recent execution queue
- [`releases/`](./releases/) — release notes
- [`incidents/`](./incidents/) — incident records

## Organization Notes

- Repo-local support-boundary docs are preferred over chat history.
- The root [`README.md`](../README.md) gives a feature overview; this directory
  is where the more honest usage and boundary docs live.
- If a topic has both a feature doc and a discussion round, treat the feature doc
  as the current operator guide and the discussion as design history.
