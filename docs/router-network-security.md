# Router Network Security Sensors

`router-network-security` is a bounded wrapper for opt-in packet security
sensors on router hosts.

It currently provides consumer-facing options for:

- Suricata
- Snort 3
- Zeek

The module does **not** try to become a full IDS/IPS management plane. Its job
is narrower:

- derive capture interfaces from existing router interface data when possible
- derive a reasonable `HOME_NET` / local network view from routed IPv4 CIDRs
- expose simple on/off and command-shaping options for each engine
- keep the engine-specific boundary honest where nixpkgs support differs

## Current Engine Boundary

### Suricata

Uses the upstream NixOS `services.suricata` module from nixpkgs and fills in
capture interfaces, `vars.address-groups.HOME_NET`, and an EVE JSON output.

This is the strongest-integrated path today.

#### Event output (EVE JSON)

The upstream module defaults `settings.outputs` to `null`. Without an output,
Suricata inspects traffic but **records nothing**: `/var/log/suricata` stays
empty and EveBox shows no events, while every unit reports `active`.
`suricata.eveLog` (on by default) fills this gap:

| Option | Default | Meaning |
| --- | --- | --- |
| `suricata.eveLog.enable` | `true` | generate an `eve-log` output |
| `suricata.eveLog.file` | `/var/log/suricata/eve.json` | EVE file; EveBox tails it by default |
| `suricata.eveLog.types` | `alert anomaly http dns tls ssh flow` | event types to log |
| `suricata.eveLog.retentionDays` | `7` | daily rotated files kept by logrotate |

Notes:

- Suricata never rotates its own logs. With `flow` and `dns` events enabled,
  `eve.json` grows by tens to hundreds of MB per day on a busy LAN. The module
  adds a daily `logrotate` stanza (`copytruncate`, compressed) run as
  Suricata's `run-as` account.
- If `eveLog.file` is outside `settings.default-log-dir`, the module creates
  its directory and adds it to the unit's `ReadWritePaths`. The upstream unit
  uses `ProtectSystem=strict` and only allows `default-log-dir`.
- Setting `suricata.extraSettings.outputs` replaces the generated output
  entirely. Rotation is then up to you.

Quick check that events are flowing:

```sh
sudo tail -n 3 /var/log/suricata/eve.json | jq -c '{event_type, src_ip, dest_ip}'
```

#### EveBox

`suricata.evebox.enable` runs EveBox on `127.0.0.1:5636` with `--no-auth`.
Put it behind a reverse proxy that restricts access (for example Caddy with a
`remote_ip` matcher for LAN/Tailnet ranges). Do not expose it directly.

EveBox stores events in `/var/lib/evebox/events.sqlite`. Without a retention
cap it is limited only by age, and with `flow` events at a busy site seven
days reached 50 GiB and filled `/`. The module passes EveBox a generated
`--config` with `database.retention`:

| Option | Default | Meaning |
| --- | --- | --- |
| `suricata.evebox.retentionDays` | `7` | days of events kept |
| `suricata.evebox.retentionSize` | `"10GB"` | database size cap (EveBox size string such as `"500MB"`); oldest events go first. `null` disables it |

EveBox 0.18 has no command-line flags for retention, so these are the way to
set it. Changing either restarts `router-evebox` on activation (the config is
a store path in `ExecStart`). On start EveBox logs
`Database retention settings: days=7, size=10000000000`; with SQLite
auto-vacuum on (`Auto-vacuum: 1`), the file shrinks as old events are deleted.

#### Inspection profiles

`suricata.profiles.<name>` names a `services.router-zones` zone pair that
Suricata inspects, alert-only. It needs `services.router-zones` and
`suricata.enable`.

```nix
services.router-network-security = {
  enable = true;
  suricata = {
    enable = true;
    profiles.iot-egress = {
      fromZone = "iot";
      toZone = "wan";
      rules = [
        ''alert tcp any any -> any any (msg:"iot beacon"; content:"BEACON"; sid:9000001; rev:1;)''
      ];
    };
  };
};
```

What a profile does:

- **Capture scope.** With `interfaces` empty, Suricata watches only the
  interfaces of the zones named by profiles, even when the firewall has no
  WAN or LAN interface list. Snort and Zeek keep their own selection. With
  `interfaces` set, every profile zone interface must be in it, or evaluation
  fails.
- **No flowtable bypass.** The profile interfaces go into
  `services.router-firewall.flowtable.excludeInterfaces`. The flowtable fast
  path starts at an ingress hook attached only to the flowtable's devices, so
  traffic that arrives on an inspected zone stays on the normal forward path,
  however old the flow is. The flowtable service replaces its ingress hooks
  and offload rules on activation or restart. If no eligible devices remain,
  it removes the flowtable and its rules. Other zone pairs keep offload when
  their devices are eligible. conntrack may still
  mark such a flow `[OFFLOAD]` (`flow add` sets the flag even when the ingress
  device is not hooked), so check the flowtable's devices
  (`nft list flowtable inet filter f`), not that flag.
- **Local rules.** `rules` are written to `/etc/suricata/router-profiles.rules`
  and loaded next to `suricata.rules`. Changing the file restarts Suricata
  when the new configuration is activated. Only single-line `alert` rules are
  accepted (no `drop`, `reject` or `pass`), and evaluation fails otherwise.
  Suricata has one detection engine, so a rule applies to the traffic of every
  profile interface: scope it with addresses and ports, or filter alerts by
  the `in_iface` field of the EVE record.
- **Failover.** Each router of a pair carries the same profile. The BACKUP sees
  no forwarded traffic and raises no alerts until it is MASTER; a flow that
  starts on the new MASTER is inspected from its first packet.

Not covered: inline blocking (NFQUEUE/IPS), which stays out of scope until the
fail-open or fail-closed choice is made, and per-pair rule sets (they need
Suricata multi-tenancy). Test: `vm-router-inspection-profiles` sends a
signature into a stream that is already well past the point a flowtable would
have offloaded it, before and after the MASTER loses power, and checks that
Suricata alerts and that the flowtable holds no inspected interface. Eval checks:
`router-network-security-profiles-eval`,
`router-network-security-profiles-flowtable-script-eval` and four
`router-network-security-profiles-*-fails-eval`.

#### Capture placement

Suricata in `pcap`/`af-packet` mode is passive: it reads a copy of the packets
and is not in the forwarding path, so a crashed sensor does not stop routing.
It can only see traffic on the router's own interfaces. Running it on another
host (a VM or a home server) needs port mirroring (SPAN/TAP), which this
module does not manage. On a single router, run Suricata on the router.

### Snort 3

Uses the packaged `pkgs.snort` binary with a repo-native systemd wrapper.

The wrapper:

- uses one of the packaged Lua profiles
- passes derived interfaces with repeated `-i`
- injects `HOME_NET` and `EXTERNAL_NET` through `--lua`
- keeps the consumer surface bounded to DAQ mode, alert mode, and extra args

It is intentionally lighter than a full Snort policy-management layer.

### Zeek

Uses the packaged `pkgs.zeek` binary with one systemd service per capture
interface because the `zeek` CLI only accepts one `-i` interface at a time.

The wrapper defaults to loading the `local` policy script and writes per-sensor
status files plus logs.

## Example

```nix
services.router-network-security = {
  enable = true;

  suricata = {
    enable = true;
    evebox.enable = true;   # UI on 127.0.0.1:5636, proxy it
  };

  snort = {
    enable = true;
    profile = "security";
    daqMode = "passive";
  };

  zeek.enable = true;
};
```

With router interface data already declared elsewhere, the module will derive
capture interfaces automatically. If you want to pin them explicitly:

```nix
services.router-network-security = {
  enable = true;
  interfaces = [ "wan0" "lan0" ];
  homeNetworks = [ "10.10.10.0/24" "192.168.50.0/24" ];
  suricata.enable = true;
};
```

## Constraints

- The module does not manage SPAN/TAP topology for you.
- Running multiple full-packet engines at once can be expensive; consumer-side
  tuning is still your responsibility.
- Suricata currently has the cleanest nixpkgs-native integration.
- Snort and Zeek are intentionally first-slice wrappers, not full policy
  orchestration layers.
