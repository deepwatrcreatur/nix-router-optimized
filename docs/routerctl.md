# `routerctl`

`routerctl` (also installed as `router-diag`) is the router's operational
CLI, packaged as `packages.<system>.routerctl` and in `pkgs/router-diag`.
Every subcommand takes `--json`.

| Command | Shows |
|---|---|
| `routerctl status` | Hostname, uptime, interfaces, health, VPN and firewall summary |
| `routerctl health` | The `health-*` units, nftables and systemd-networkd |
| `routerctl interfaces` | Addresses, operstate and NIC offload profiles |
| `routerctl diagnostics` | Kernel sysctls and conntrack usage |
| `routerctl firewall summary\|explain\|trace` | nftables counters, zone policy for a flow, live nftrace |
| `routerctl ha` | VRRP role, priority, WAN health pin, conntrackd sync, Kea HA state (`--pair` for readiness, `handover` for planned step-down) |
| `routerctl leases` | Current Kea DHCPv4 leases |
| `routerctl dns` | Technitium zones: type, serial and sync state |
| `routerctl routes` | Kernel main-table routes and the FRR RIB |

Run the last four as root: they read `/run/kea/dhcp4.sock` and the
Technitium API token.

## JSON contract for `ha`, `leases`, `dns` and `routes`

Each output has a top-level `schema_version` (currently `1`), which changes
only on incompatible changes. Every section has `available` and `reason`.
A service that is not configured or not running gives
`"available": false` with a reason; it is not an error, and the exit code
stays 0. Scripts should check `available` before reading the other fields.

No output contains the Technitium API token or keepalived's configuration
(which holds the VRRP password).

### `routerctl ha --json`

```json
{
  "schema_version": 1,
  "node": "router1",
  "generation": "/nix/store/...-nixos-system-router1-...",
  "configuration_revision": "11391aed5be6...",
  "policy_fingerprint": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
  "vrrp": {
    "available": true,
    "reason": null,
    "role": "master",
    "role_since": 1795200000,
    "priority": 100,
    "configured_priority": 100,
    "keepalived_active": true,
    "wan_health_pinned": false,
    "handover_pinned": false,
    "handover_until": null
  },
  "wan": {
    "available": true,
    "reason": null,
    "configured": true,
    "interface": "eth1",
    "operstate": "up",
    "ipv4_addresses": ["198.51.100.50/24"],
    "ipv6_addresses": [],
    "has_default_v4": true,
    "has_default_v6": false,
    "ipv4_forwarding": true,
    "ipv6_forwarding": true
  },
  "conntrack": {
    "available": true,
    "reason": null,
    "configured": true,
    "active": true,
    "external_cache_entries": 3168,
    "internal_cache_entries": 93,
    "packets_sent": 280,
    "packets_recv": 5624,
    "last_sync_age_seconds": 12
  },
  "kea_ha": {
    "available": true,
    "reason": null,
    "state": "load-balancing",
    "scopes": ["router1"],
    "unsent_update_count": 0
  },
  "dns": {
    "available": true,
    "reason": null,
    "zones": []
  }
}
```

- `configuration_revision` comes from `system.configurationRevision` (stored in
  `/etc/router-ha/pair.json`) so both nodes of a pair can compare a shared
  deployment revision while `generation` retains each node's individual
  `/run/current-system` store path as diagnostic metadata.
- `policy_fingerprint` is the 64-character SHA-256 digest of
  `services.router-ha.sharedPolicyFile` (stored in `/etc/router-ha/pair.json`).
  It covers shared `firewall` (including `hairpinNat` and interface-normalized
  `extra*Rules`), `security` (`router-security-hardened` `macSecurity` and
  `egressBogonBlocking`), `zones`, `kea` (including DHCPv4 HA mode, heartbeat,
  and takeover settings), and `vrrp` policy while excluding per-node fields
  (`hostName`, VRRP role/priority, physical NIC names, and unicast/conntrack/Kea
  peer addresses).
- `vrrp.role` comes from `/run/router-ha/role` (`master`, `backup` or
  `fault`), and `role_since` is when it last changed (Unix time). A stopped
  keepalived leaves `backup` there (its stop hook demotes the node), so
  check `keepalived_active` as well.
- `wan_health_pinned` is true after `router-ha.wan.healthCheck` made this
  node yield; see
  [router-ha-pair-guide.md](./router-ha-pair-guide.md#wan-health-tracking-wanhealthcheck).
- `kea_ha` comes from Kea's `ha-heartbeat` and is unavailable when
  `router-kea.dhcp4.ha` is off.
- `conntrack` reports `conntrackd -s cache` / `-s network` counts and the age
  since the last confirmed sync (`/run/router-ha/conntrack-last-sync`, which
  `conntrackd-sync-heartbeat` refreshes while packets arrive from the peer).

### `routerctl ha --pair --json`

Queries both the local node and its VRRP peer (over the peer-restricted
read-only `router-ha-pair-status.service` endpoint configured in
`/etc/router-ha/pair.json`, or `--peer-url` / `--peer-file`) and evaluates
maintenance handover readiness:

```json
{
  "schema_version": 1,
  "ready": true,
  "reasons": [],
  "checks": [],
  "peer_reachable": true,
  "skew": {
    "detected": false,
    "generation_mismatch": false,
    "policy_mismatch": false,
    "local_revision": "11391aed5be6...",
    "peer_revision": "11391aed5be6...",
    "local_generation": "/nix/store/...-nixos-system-router1-...",
    "peer_generation": "/nix/store/...-nixos-system-router2-...",
    "local_policy_fingerprint": "9f86d081...",
    "peer_policy_fingerprint": "9f86d081..."
  },
  "local": { "...": "same shape as routerctl ha --json" },
  "peer": { "...": "same shape as routerctl ha --json" }
}
```

- **Invariant:** Maintenance readiness is strictly read-only and **never feeds
  keepalived VRRP election**. A failed check blocks planned handover / rolling
  upgrades without causing an unscheduled failover.
- **Pair skew (`skew`):** Reported for operator visibility (and shown on the
  `Skew:` line of human-readable `routerctl ha --pair` output), **strictly
  non-blocking** — `generation_mismatch` and `policy_mismatch` are never added
  to `reasons` and never fail `ready` or `routerctl ha handover`, so intentional
  rolling upgrades can proceed cleanly. `generation_mismatch` compares
  `configuration_revision` (returning `false` when unset on either node) while
  keeping per-node `/run/current-system` store paths in `local_generation` and
  `peer_generation`. `policy_mismatch` compares each node's
  `policy_fingerprint`.
- Reason codes emitted in `reasons` (with per-node details in `checks`):
  - `peer_unreachable` — peer status endpoint did not respond with valid JSON.
  - `vrrp_unavailable`, `vrrp_inactive`, `vrrp_fault`, `vrrp_split_brain`,
    `vrrp_no_master` — VRRP role/keepalived health failure on either node.
  - `wan_health_pinned` — either node has its VRRP priority pinned to 1.
  - `handover_pinned` — either node currently has an active planned handover hold.
  - `conntrack_stale` — `conntrackd` is stopped/unavailable on either node,
    exceeds `--conntrack-max-age` (default 300 s), or the BACKUP external
    cache is empty while MASTER has active flows.
  - `kea_partner_down` — Kea HA is unavailable on either node, not in
    `load-balancing`/`hot-standby`, or has unsent lease updates.
  - `dns_lag` — Technitium is unavailable on one node, any zone has
    `sync_failed`/`notify_failed`/`expired`, or SOA serials diverge between
    MASTER and BACKUP.

### `routerctl ha handover`

Reversible, planned VRRP step-down for rolling upgrades and maintenance.
**Never stops or restarts `keepalived`.**

```bash
routerctl ha handover --hold-minutes 15 --json   # step down and hold BACKUP for 15 min
routerctl ha handover --hold-seconds 60 --json   # explicit hold in seconds
routerctl ha handover --cancel --json            # lift hold early and restore normal priority
```

Behavior:
1. Checks that the local node is VRRP `master` and `routerctl ha --pair`
   reports `ready: true`. If not ready, exits non-zero without touching any
   runtime state.
2. Writes `/run/router-ha/handover-until` (tracked by `router_ha_handover_pin`,
   weight `-253`, pinning priority to 1 for the hold duration) and a brief
   `/run/router-ha/handover-yield-until` (tracked by `router_ha_handover_yield`,
   weight `0`, triggering a momentary `FAULT` so the peer takes over immediately
   without waiting for `preempt_delay`).
3. Polls until the local node is `backup` with `keepalived` still active, the
   peer is `master`, and the peer has its WAN lease, default route(s), and
   IPv4/IPv6 forwarding active. If verification times out (`--timeout`, default
   `45` s), clears both hold files and exits non-zero.
4. Once the hold expires (or `--cancel` is run, or `keepalived` restarts),
   normal VRRP priority is restored and the higher-priority node reclaims
   `master` after `preemptDelay`.

### `routerctl leases --json`

```json
{
  "schema_version": 1,
  "available": true,
  "reason": null,
  "source": "control-socket",
  "leases": [
    {"address": "10.0.10.100", "hwaddr": "02:00:00:00:10:01",
     "hostname": null, "subnet_id": 1, "expires": 1795203600}
  ]
}
```

DHCPv4 only; there is no DHCPv6 server module. `source` is
`control-socket` when Kea's `lease_cmds` hook is loaded (router-kea loads it
with `dhcp4.ha`). Otherwise it is `memfile`: the leases are read from
`/var/lib/kea/dhcp4.leases`, keeping only unexpired leases in the default
state. Leases past their expiry are left out from either source.

### `routerctl dns --json`

```json
{
  "schema_version": 1,
  "available": true,
  "reason": null,
  "zones": [
    {"name": "home.arpa", "type": "Primary", "disabled": false,
     "soa_serial": 12, "sync_failed": false, "notify_failed": false,
     "expired": false}
  ]
}
```

The token comes from the router-technitium bootstrap token, or from
`TECHNITIUM_API_KEY_FILE` (set for login shells when `apiKeySecretName` is
used). Internal zones are left out. Under `zoneReplication.ha`, the VRRP master
shows a zone as `Primary` and the standby as `Secondary`. A Technitium API
error (it returns HTTP 200 with `"status": "error"`) is reported as
unavailable with the API's message.

### `routerctl routes --json`

```json
{
  "schema_version": 1,
  "kernel": {"available": true, "reason": null, "ipv4": [], "ipv6": []},
  "frr": {"available": false, "reason": "frr is not running (FRR not enabled or stopped)"}
}
```

`kernel.ipv4` and `kernel.ipv6` are `ip -j route show table main` as is;
`frr.ipv4` and `frr.ipv6` are `vtysh -c "show ip[v6] route json"` as is. Both
use their tools' own field names.

## Tests

`vm-router-kea-ha` asserts the `ha` and `leases` shapes (Kea in
`partner-down`, every client lease listed), plus `dns`, `routes` and `vrrp`
reporting unavailable. It also checks that the stopped primary reports Kea
as unavailable. `vm-router-technitium-zone-ha` asserts the VRRP role,
Primary/Secondary zone types on each node, `leases` unavailable, and that
no output contains the API token. `vm-router-ha-pair-readiness` exercises
`routerctl ha --pair --json` under steady state and `conntrack_stale`,
`kea_partner_down`, and `dns_lag` mutations. `vm-router-ha-handover` exercises
`routerctl ha handover` refusal on an unready peer, live NATed TCP stream
survival across planned handover without stopping `keepalived`, preemption
suppression during the hold, automatic hand-back, and `--cancel`.
