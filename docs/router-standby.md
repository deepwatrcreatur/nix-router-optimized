# Cold Standby (`services.router-standby`)

A cold standby is a second router that stays out of the way until an
operator promotes it: its WAN link is down, it asks the modem for no lease,
and it runs nothing that would answer LAN clients. Use it when automatic
failover (`services.router-ha`, VRRP) is not wanted or not possible, for
example as the fallback after aborting a VRRP rollout, or with an ISP modem
that binds its single lease to one router.

For automatic failover use [`router-ha`](./router-ha-pair-guide.md) instead;
the two cannot be enabled together.

## What it enforces

```nix
services.router-standby = {
  enable = true;
  # Further units that need the WAN or must run on one router only.
  units = [ "pangolin.service" "gerbil.service" ];
};
```

- **The WAN stays down.** Every network in `wanNetworks` (by default all
  WANs `router-networking` manages, from `networkNames.wan`) gets
  `ActivationPolicy=always-down`, `DHCP=no` and `IPv6AcceptRA=no`, forced
  over any other definition. A modem that hands its single lease to
  whichever router asks therefore never sees a request from the standby.
- **Listed units do not start at boot** (`wantedBy` and `requiredBy` are
  cleared). Each must be defined by some module.
- **Evaluation fails** if the standby would still compete with the primary:
  - `router-ha`, `router-kea`, `router-dhcp`, `router-ddns`, `router-upnp`,
    `router-pppoe` or `router-mdns` is enabled, or nixpkgs Kea
    (`services.kea.dhcp4`, `dhcp6`, `dhcp-ddns`);
  - any other networkd network sends RAs (`IPv6SendRA`), serves DHCP
    (`DHCPServer`) or requests prefix delegation (`DHCPPrefixDelegation`).
    With `router-networking`, set `ipv6SendRA = false` and
    `dhcpPrefixDelegation = false` on the routed interfaces;
  - `networking.useDHCP` is on;
  - `wanNetworks` is empty or names a network with no `matchConfig`.

What the standby may still run is up to you: DNS secondaries, monitoring,
SSH and anything else that does not answer for the gateway.

## Promotion

Promote with a specialisation that leaves the standby off and turns the
primary's services on, and activate it with `switch-to-configuration test`,
so a reboot returns the router to standby:

```nix
specialisation.primary.configuration = {
  services.router-standby.enable = lib.mkForce false;
  services.router-networking.routedInterfaces.lan.ipv6SendRA = lib.mkForce true;
  services.router-kea.enable = lib.mkForce true;
};
```

```sh
sudo /run/current-system/specialisation/primary/bin/switch-to-configuration test
```

Before promoting, make sure the old primary is off the LAN and the WAN; two
routers asking for the same lease, or both answering for the gateway, is the
failure this mode exists to prevent.

## Tests

- `router-standby-eval`: the WAN guard, the default `wanNetworks`, and boot
  removal of listed units.
- `router-standby-*-fails-eval`: each refused configuration fails on its own
  assertion (Kea, router-ha, LAN RAs, an undefined unit, an unknown or
  missing WAN).
- `vm-router-standby`: next to an ISP that leases to anyone, the standby
  keeps its WAN down, takes no lease and does not start its units; the
  `primary` specialisation raises the WAN, gets a lease and starts them; a
  reboot returns it to standby. Removing the WAN guard fails the first
  subtest ("the standby raised its WAN").
