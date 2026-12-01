{
  self,
  lib,
  eval,
}:

# Builds the systemd units that carry each module's generated scripts, so
# their shellcheck (modules/lib/shell.nix) runs in CI; eval checks only
# compute drvPath and never build a script. router-ha's, router-ddns's and
# router-technitium's (and dns-blocklists') scripts are covered by
# router-ha-scripts-build and router-technitium-*-scripts-build.
let
  firewall = {
    services.router-firewall = {
      enable = true;
      wanInterfaces = [ "wan0" "wan0.40" ];
      lanInterfaces = [ "lan0" ];
    };
  };
in
{
  router-modules-scripts-build-monitoring = eval.mkNixosUnitsBuildCheck "router-modules-scripts-monitoring" [
    "prometheus"
    "netdata"
    "ntopng"
  ] [
    # router-homelab imports the monitoring and ntopng modules.
    self.nixosModules.router-homelab
    {
      router.monitoring = {
        enable = true;
        listenAddress = "10.10.10.1";
        waitForListenAddress = true;
      };
      services.router-homelab = {
        enable = true;
        listenAddress = "10.10.10.1";
        waitForListenAddress = true;
      };
      services.router-ntopng = {
        enable = true;
        listenAddress = "10.10.10.1";
        waitForListenAddress = true;
      };
    }
  ];

  router-modules-scripts-build-network = eval.mkNixosUnitsBuildCheck "router-modules-scripts-network" [
    "router-multicast"
    "router-ipsec"
    "router-suricata"
    "pangolin"
  ] [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-zones
    self.nixosModules.router-multicast
    self.nixosModules.router-ipsec
    self.nixosModules.router-network-security
    self.nixosModules.router-pangolin
    firewall
    {
      services.router-networking.routedInterfaces.lan = {
        device = "lan0";
        role = "lan";
        ipv4Address = "10.10.10.1/24";
      };
      services.router-multicast = {
        enable = true;
        upstream.interface = "wan0.40";
        downstreams = [ "lan0" ];
      };
      services.router-zones = {
        enable = true;
        zones = {
          lan.interfaces = [ "lan0" ];
          vpn = { };
        };
      };
      services.router-ipsec = {
        enable = true;
        tunnels.branch = {
          ifId = 10;
          address = "169.254.10.1/30";
          remote.address = "203.0.113.20";
          pskFile = "/run/agenix/ipsec-branch";
          zone = "vpn";
          routes = [ "10.20.0.0/16" ];
        };
      };
      services.router-network-security = {
        enable = true;
        suricata.enable = true;
      };
      services.router-pangolin = {
        enable = true;
        baseDomain = "example.com";
        dashboardDomain = "pangolin.example.com";
        letsEncryptEmail = "admin@example.com";
      };
    }
  ];

  router-modules-scripts-build-kea = eval.mkNixosUnitsBuildCheck "router-modules-scripts-kea" [ "kea" ] [
    self.nixosModules.router-kea
    {
      services.router-kea = {
        enable = true;
        exporter.enable = false;
        dhcp4 = {
          interfaces = [ "lan0" ];
          subnet = "10.10.10.0/24";
          gatewayAddress = "10.10.10.1";
          poolRanges = [
            {
              start = "10.10.10.100";
              end = "10.10.10.199";
            }
          ];
        };
        ddns = {
          enable = true;
          tsigKeyFile = "/run/agenix/kea-ddns";
          forwardZone = "home.example";
          reverseZone = "10.10.10.in-addr.arpa";
        };
      };
    }
  ];
}
