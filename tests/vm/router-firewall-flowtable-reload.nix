{
  self,
  lib,
  pkgs,
}:

# router-firewall's flowtable survives an nftables reload. The static ruleset
# is loaded with `flush ruleset`, which drops the flowtable that
# router-firewall-flowtable adds once the interfaces are up; the unit must be
# reloaded with nftables, and a forwarded flow must be offloaded again.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };
in
mkRouterTest {
  name = "router-firewall-flowtable-reload";

  nodes = {
    wanPeer = { pkgs, ... }: {
      virtualisation.vlans = [ 1 ];
      networking = {
        useNetworkd = true;
        firewall.enable = false;
      };
      systemd.network.networks."10-wan" = {
        matchConfig.Name = "eth1";
        address = [ "198.51.100.1/24" ];
      };
      services.iperf3.enable = true;
    };

    router = { pkgs, ... }: {
      imports = [ self.nixosModules.default ];

      virtualisation.vlans = [ 1 2 ];

      systemd.network.enable = true;

      services.router-networking = {
        enable = true;
        wan = {
          device = "eth1";
          mode = "static";
          ipv4Address = "198.51.100.2/24";
          gateway4 = "198.51.100.1";
          dns = [ "198.51.100.1" ];
        };
        routedInterfaces.lan = {
          device = "eth2";
          ipv4Address = "10.0.10.1/24";
          dns = [ "10.0.10.1" ];
        };
      };

      services.router-firewall = {
        enable = true;
        wanInterfaces = [ "eth1" ];
        lanInterfaces = [ "eth2" ];
        enableIpv4Masquerade = true;
      };

      environment.systemPackages = [ pkgs.conntrack-tools ];
    };

    client = { pkgs, ... }: {
      virtualisation.vlans = [ 2 ];
      networking = {
        useNetworkd = true;
        firewall.enable = false;
      };
      systemd.network.networks."10-lan" = {
        matchConfig.Name = "eth1";
        address = [ "10.0.10.50/24" ];
        gateway = [ "10.0.10.1" ];
      };
      environment.systemPackages = [ pkgs.iperf3 ];
    };
  };

  testScript = ''
    def assert_flowtable():
        flowtable = router.succeed("nft list flowtable inet filter f")
        assert "eth1" in flowtable and "eth2" in flowtable, flowtable
        router.succeed("nft list chain inet filter forward | grep -q 'flow add @f'")

    def assert_offloaded(log):
        router.succeed("conntrack -F")
        client.succeed(f"iperf3 -c 198.51.100.1 -R -t 8 >{log} 2>&1 &")
        router.wait_until_succeeds("conntrack -L 2>/dev/null | grep -q OFFLOAD", timeout=20)
        client.wait_until_succeeds(f"grep -q 'iperf Done' {log}", timeout=30)

    start_all()
    wanPeer.wait_for_unit("iperf3.service")
    router.wait_for_unit("router-firewall-flowtable.service")
    client.wait_until_succeeds("ping -c1 -W1 198.51.100.1", timeout=60)

    with subtest("forwarded flows are offloaded after boot"):
        assert_flowtable()
        assert_offloaded("/tmp/boot.log")

    with subtest("an nftables reload brings the flowtable back"):
        router.succeed("systemctl reload nftables.service")
        router.wait_until_succeeds("nft list flowtable inet filter f", timeout=60)
        assert_flowtable()
        assert_offloaded("/tmp/reload.log")

    with subtest("an nftables restart brings the flowtable back"):
        router.succeed("systemctl restart nftables.service")
        router.wait_until_succeeds("nft list flowtable inet filter f", timeout=60)
        assert_flowtable()
        router.succeed("systemctl is-active router-firewall-flowtable.service")
        assert_offloaded("/tmp/restart.log")
  '';
}
