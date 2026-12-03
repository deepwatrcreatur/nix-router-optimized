{
  self,
  lib,
  eval,
}:

# Cold-standby guards (router-4gf): what services.router-standby forces on
# the WAN, the units it takes out of boot, and the configurations it refuses.
let
  standby =
    {
      standbyCfg ? { },
      lanRa ? false,
      extra ? { },
    }:
    [
      self.nixosModules.router-networking
      self.nixosModules.router-standby
      self.nixosModules.router-kea
      self.nixosModules.router-ha
      ({ pkgs, ... }: lib.recursiveUpdate {
        services.router-networking = {
          enable = true;
          wan = {
            device = "wan0";
            mode = "dhcp";
          };
          routedInterfaces.lan = {
            device = "lan0";
            ipv4Address = "10.10.10.3/24";
            ipv6SendRA = lanRa;
            dhcpPrefixDelegation = false;
          };
        };
        services.router-standby = { enable = true; } // standbyCfg;
        # A consumer unit the standby must not start, as its module would at boot.
        systemd.services.tunnel-edge = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      } extra)
    ];

  check = name: modules: assertions: eval.mkNixosEvalCheck name (modules ++ [ ({ config, ... }: { assertions = assertions config; }) ]);
  fails = eval.mkNixosAssertionFailureCheck;
in
{
  router-standby-eval =
    check "router-standby" (standby { standbyCfg.units = [ "tunnel-edge.service" ]; }) (config:
      let
        wan = config.systemd.network.networks."10-router-wan-primary";
      in
      [
        {
          assertion = config.services.router-standby.wanNetworks == [ "10-router-wan-primary" ];
          message = "wanNetworks must default to router-networking's WAN networks.";
        }
        {
          assertion =
            wan.linkConfig.ActivationPolicy == "always-down"
            && wan.networkConfig.DHCP == "no"
            && wan.networkConfig.IPv6AcceptRA == false;
          message = "the standby WAN must stay down with no DHCP client and no RAs accepted.";
        }
        {
          assertion = config.systemd.services.tunnel-edge.wantedBy == [ ];
          message = "units must be taken out of boot.";
        }
      ]);

  # networkd's string forms: "no" is accepted, "yes" is refused.
  router-standby-string-values-eval = check "router-standby-string-values" (standby {
    extra.systemd.network.networks."30-extra" = {
      matchConfig.Name = "extra0";
      networkConfig = { IPv6SendRA = "no"; DHCPServer = "no"; DHCPPrefixDelegation = "no"; };
    };
  }) (_: [ ]);

  router-standby-string-ra-fails-eval = fails "router-standby-string-ra" "networks 30-extra send RAs" (standby {
    extra.systemd.network.networks."30-extra" = {
      matchConfig.Name = "extra0";
      networkConfig.IPv6SendRA = "yes";
    };
  });

  router-standby-kea-fails-eval = fails "router-standby-kea" "must not enable services.router-kea" (standby {
    extra.services.router-kea = {
      enable = true;
      dhcp4 = {
        interfaces = [ "lan0" ];
        subnet = "10.10.10.0/24";
        gatewayAddress = "10.10.10.1";
        poolRanges = [ { start = "10.10.10.100"; end = "10.10.10.199"; } ];
      };
    };
  });

  router-standby-vrrp-fails-eval = fails "router-standby-vrrp" "must not enable services.router-ha" (standby {
    extra.services.router-ha = {
      enable = true;
      role = "backup";
      vrrpPasswordFile = "/run/keys/vrrp";
      virtualIp = "10.10.10.1/24";
      vrrpInterface = "lan0";
      routerAdvertisements.mode = "vrrp-owner";
    };
  });

  router-standby-lan-ra-fails-eval = fails "router-standby-lan-ra" "networks 20-router-lan send RAs" (standby { lanRa = true; });

  router-standby-undefined-unit-fails-eval = fails "router-standby-undefined-unit" "units names units no module defines: not-defined.service" (standby {
    standbyCfg.units = [ "not-defined.service" ];
  });

  router-standby-unknown-wan-fails-eval = fails "router-standby-unknown-wan" "wanNetworks names networks with no matchConfig: 10-no-such-wan" (standby {
    standbyCfg.wanNetworks = [ "10-no-such-wan" ];
  });

  router-standby-no-wan-fails-eval = fails "router-standby-no-wan" "needs at least one WAN" (standby {
    standbyCfg.wanNetworks = [ ];
  });
}
