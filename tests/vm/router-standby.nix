{
  self,
  lib,
  pkgs,
}:

# Cold standby (router-4gf): next to an ISP that hands a lease to anyone who
# asks, a services.router-standby router keeps its WAN down, takes no lease
# and starts none of its standby units. Activating a specialisation without
# the standby (the operator's promotion) raises the WAN and starts them; a
# reboot returns the router to standby.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) isp;
in
mkRouterTest {
  name = "router-standby";

  nodes = {
    inherit isp;

    router = { pkgs, ... }: {
      imports = [
        self.nixosModules.router-networking
        self.nixosModules.router-standby
      ];
      virtualisation.vlans = [ 1 2 ];
      networking.firewall.enable = false;

      services.router-networking = {
        enable = true;
        waitOnline = false;
        wan = {
          device = "eth1";
          mode = "dhcp";
        };
        routedInterfaces.lan = {
          device = "eth2";
          ipv4Address = "10.0.10.3/24";
          ipv6SendRA = false;
          dhcpPrefixDelegation = false;
        };
      };

      services.router-standby = {
        enable = true;
        units = [ "tunnel-edge.service" ];
      };
      # Stands in for a consumer unit that needs the WAN (Pangolin's gerbil).
      systemd.services.tunnel-edge = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      };

      # The operator's promotion: `switch-to-configuration test`, so a reboot
      # returns to standby.
      specialisation.primary.configuration = {
        services.router-standby.enable = lib.mkForce false;
        services.router-networking.routedInterfaces.lan.ipv6SendRA = lib.mkForce true;
      };
    };
  };

  testScript = ''
    def wan_up():
        return "UP" in router.succeed("ip -o link show dev eth1").split(">")[0]

    def wan_address():
        return router.execute("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.'")[0] == 0

    def isp_leases():
        return isp.succeed("cat /var/lib/dnsmasq/dnsmasq.leases 2>/dev/null || true").strip()

    def assert_standby():
        assert not wan_up(), "the standby raised its WAN"
        assert not wan_address(), "the standby holds a WAN address"
        entered = router.succeed("systemctl show -P ActiveEnterTimestampMonotonic tunnel-edge.service").strip()
        assert entered == "0", f"the standby started tunnel-edge ({entered})"

    start_all()
    isp.wait_for_unit("dnsmasq.service")
    router.wait_for_unit("multi-user.target")

    with subtest("standby: the WAN stays down and the ISP hands out no lease"):
        # Longer than a DHCP client needs to get a lease from dnsmasq here.
        router.sleep(20)
        assert_standby()
        assert isp_leases() == "", f"the ISP leased to the standby: {isp_leases()}"

    with subtest("promotion: the primary specialisation raises the WAN and starts the units"):
        router.succeed("/run/current-system/specialisation/primary/bin/switch-to-configuration test")
        router.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.'", timeout=60)
        router.wait_for_unit("tunnel-edge.service")
        assert isp_leases() != "", "the promoted router got an address but the ISP shows no lease"

    with subtest("a reboot returns the router to standby"):
        router.shutdown()
        router.start()
        router.wait_for_unit("multi-user.target")
        router.sleep(10)
        assert_standby()
  '';
}
