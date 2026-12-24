# OpenTunnel client

Import `nixosModules.router-opentunnel` on the machine running the application.
The default router module includes it. Both the service and each route default
to disabled. The flake packages the upstream 0.7.0 Linux binaries for x86-64
and ARM64 as `packages.<system>.opentunnel`.

## Single host

Enabling this example enrolls a profile with the public OpenTunnel relay and
publishes the HTTP listener on 127.0.0.1 port 9000. Use a disposable listener
that validates webhook signatures. The client opens no inbound firewall ports.

```nix
{
  services.router-opentunnel = {
    enable = true;
    routes.webhook = {
      enable = true;
      port = 9000;
    };
  };
}
```

The relay forwards encrypted traffic. The client terminates TLS. Anyone with
the URL can send requests. The application sees a local peer and untrusted
headers. Never publish a listener that grants access based on loopback origin.
Route labels are visible in the Nix store. See the
[upstream trust model](https://github.com/anomalyco/opentunnel/blob/v0.7.0/docs/trust-boundary.md).

Check `journalctl -u router-opentunnel.service` for the assigned hostname.
Test an authorized request to `https://webhook.<assigned-hostname>` from
outside the LAN and verify that an unsigned request fails. Set
`services.router-opentunnel.hostname` to the assigned hostname to display
dashboard links. This setting cannot reserve or transfer a name. Dashboard
status reflects the shared systemd process. Check each route separately.

The module replaces the entire runtime route file on each service start.
Remove a route and rebuild to withdraw it. Disable the service to withdraw
all routes. The private identity under `/var/lib/router-opentunnel/data`
survives service stops. Keep it out of Git and the Nix store. Disabling the
unit leaves the upstream registration intact. Running the CLI as your own
user operates on a separate profile.

## VRRP

Keep provider settings separate from gateway selection. For a first trial,
enable the client only on the preferred member and append the following on
that same member in its existing HA configuration.

```nix
{
  services.router-ha.masterOnlyUnits = [ "router-opentunnel.service" ];
}
```

This deliberately withdraws the endpoint during failover. An independent
profile on the backup gets a different hostname. For a stable URL through
router transitions, first try running one client on a dedicated LAN
application host that uses the VRRP gateway. Test reconnection after a WAN
change. Do not copy live identity directories between active clients.

## Lab validation

Run `nix build .#checks.x86_64-linux.router-opentunnel-eval` to check the
rendered profile, rejected configurations, daemon socket and VRRP boot policy.
Run `nix build .#checks.x86_64-linux.vm-router-opentunnel` for a simulated ISP
and two routers. It uses the real daemon with an offline status probe in place
of enrollment. It checks service withdrawal on demotion, absence on the
backup and persistent state on handback. It cannot verify public connectivity.

For an end-to-end test in an isolated pair with a
disposable listener, confirm the backup starts without the unit, demote the
preferred member, and verify the public endpoint stops serving. Restore the
preferred member and verify the original URL and authentication again.
Before considering shared identity, validate exclusive ownership during a
partition, renewal, and recovery after an unclean shutdown.

A self-hosted relay is a separate deployment. It requires a public ingress
host, domain and certificate provisioning. See the
[server guide](https://github.com/anomalyco/opentunnel/blob/v0.7.0/docs/server.md).
