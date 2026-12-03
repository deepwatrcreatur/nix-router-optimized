{
  self,
  lib,
  pkgs,
}:

# Two HA routers share a PPPoE ISP access concentrator on vlan 1 and a LAN on
# vlan 2 (VIP 10.0.10.1). Proves single-active PPPoE ownership:
# 1. Only the VRRP MASTER runs pppd-wan.service and establishes a PPPoE session;
#    the BACKUP never dials and the ISP sees exactly one active PPP session.
# 2. A LAN client reaches an upstream IP behind the ISP over the MASTER's ppp0.
# 3. On MASTER power loss (crash), the BACKUP promotes to MASTER, starts
#    pppd-wan.service, brings up ppp0, and restores client connectivity.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  mkPppoeRouter =
    {
      role,
      lanAddress,
    }:
    { pkgs, ... }:
    {
      imports = [
        self.nixosModules.router-networking
        self.nixosModules.router-pppoe
        self.nixosModules.router-ha
      ];

      virtualisation.vlans = [
        1
        2
      ];

      networking = {
        firewall.enable = false;
        nftables = {
          enable = true;
          ruleset = ''
            table ip nat {
              chain postrouting {
                type nat hook postrouting priority 100; policy accept;
                oifname "ppp0" masquerade
              }
            }
          '';
        };
      };

      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

      services.router-networking = {
        enable = true;
        waitOnline = false;
        routedInterfaces.lan = {
          device = "eth2";
          ipv4Address = lanAddress;
        };
      };

      # Keep the underlying PPPoE transport NIC up without an IPv4 address.
      systemd.network.networks."15-pppoe-phys" = {
        matchConfig.Name = "eth1";
        networkConfig = {
          ConfigureWithoutCarrier = true;
          LinkLocalAddressing = "no";
        };
        linkConfig.RequiredForOnline = "no";
      };

      environment.etc."router-ha/vrrp-password".text = "vmtest1";
      environment.etc."ppp/wan-creds" = {
        mode = "0600";
        text = ''
          password "testsecret"
        '';
      };

      services.router-pppoe = {
        enable = true;
        peerName = "wan";
        interfaceName = "ppp0";
        physicalDevice = "eth1";
        username = "router-user";
        credentialsFile = "/etc/ppp/wan-creds";
        enableIpv6 = false;
        ha.singleActiveOwner = true;
        extraConfig = ''
          lcp-echo-interval 2
          lcp-echo-failure 3
        '';
      };

      services.router-ha = {
        enable = true;
        inherit role;
        vrrpPasswordFile = "/etc/router-ha/vrrp-password";
        virtualIp = "10.0.10.1/24";
        vrrpInterface = "eth2";
        routerAdvertisements.mode = "vrrp-owner";
      };

      environment.systemPackages = [
        pkgs.iproute2
      ];
    };
in
mkRouterTest {
  name = "router-ha-pppoe";

  nodes = {
    isp = { pkgs, ... }: {
      virtualisation.vlans = [ 1 ];
      networking = {
        useNetworkd = true;
        firewall.enable = false;
      };
      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

      systemd.network.networks."10-pppoe-eth" = {
        matchConfig.Name = "eth1";
        networkConfig = {
          ConfigureWithoutCarrier = true;
          LinkLocalAddressing = "no";
        };
      };

      # Upstream loopback target that LAN clients ping through the PPPoE link.
      systemd.network.netdevs."20-upstream" = {
        netdevConfig = {
          Name = "dummy0";
          Kind = "dummy";
        };
      };
      systemd.network.networks."20-upstream" = {
        matchConfig.Name = "dummy0";
        address = [ "203.0.113.1/32" ];
      };

      environment.etc."ppp/pap-secrets" = {
        mode = "0600";
        text = ''
          "router-user" * "testsecret" *
        '';
      };
      environment.etc."ppp/pppoe-server-options".text = ''
        require-pap
        lcp-echo-interval 2
        lcp-echo-failure 3
        mtu 1492
        mru 1492
      '';

      systemd.services.pppoe-server = {
        description = "Simulated ISP PPPoE Access Concentrator";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        path = [ pkgs.ppp pkgs.rp-pppoe ];
        serviceConfig = {
          ExecStart = "${pkgs.rp-pppoe}/bin/pppoe-server -F -I eth1 -L 198.51.100.1 -R 198.51.100.50 -N 4 -O /etc/ppp/pppoe-server-options";
          Restart = "on-failure";
          RestartSec = "1s";
        };
      };
    };

    router1 = mkPppoeRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
    };

    router2 = mkPppoeRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
    };

    client = { pkgs, ... }: {
      virtualisation.vlans = [ 2 ];
      networking = {
        useNetworkd = true;
        firewall.enable = false;
      };
      systemd.network.networks."10-lan" = {
        matchConfig.Name = "eth1";
        address = [ "10.0.10.100/24" ];
        routes = [ { Gateway = "10.0.10.1"; } ];
      };
      environment.systemPackages = [ pkgs.iputils ];
    };
  };

  testScript = ''
    def wait_role(r, role):
        r.wait_until_succeeds(f"grep -qx {role} /run/router-ha/role", timeout=60)

    def wait_ppp_up(r):
        r.wait_until_succeeds(
            "ip -4 addr show dev ppp0 2>/dev/null | grep -q 'inet 198.51.100.'",
            timeout=60,
        )

    def isp_ppp_count():
        out = isp.succeed("ip -o link show | grep -cE '^[0-9]+: ppp[0-9]+:' || true").strip()
        return int(out)

    start_all()
    isp.wait_for_unit("pppoe-server.service")
    for r in [router1, router2]:
        r.wait_until_succeeds("systemctl is-active keepalived.service", timeout=60)
    client.wait_for_unit("multi-user.target")

    with subtest("Only MASTER runs PPPoE; BACKUP never opens a second session"):
        wait_role(router1, "master")
        wait_role(router2, "backup")
        wait_ppp_up(router1)

        # Client reaches upstream through router1's PPPoE tunnel.
        client.wait_until_succeeds("ping -c 1 -W 2 203.0.113.1", timeout=30)

        # BACKUP must NOT run pppd-wan or have ppp0.
        r2_state = router2.succeed("systemctl is-active pppd-wan.service || true").strip()
        assert r2_state != "active", f"BACKUP unexpectedly active: {r2_state}"
        router2.fail("ip link show dev ppp0")

        # ISP must see exactly 1 active PPPoE session.
        count = isp_ppp_count()
        assert count == 1, f"expected 1 PPPoE session on ISP, saw {count}"

    with subtest("Failover on MASTER power loss starts PPPoE on BACKUP"):
        router1.crash()
        wait_role(router2, "master")
        wait_ppp_up(router2)

        # Client regains upstream connectivity through router2's PPPoE tunnel.
        client.wait_until_succeeds("ping -c 2 -W 2 203.0.113.1", timeout=60)

        r2_state = router2.succeed("systemctl is-active pppd-wan.service").strip()
        assert r2_state == "active", f"promoted router2 pppd-wan not active: {r2_state}"
  '';
}
