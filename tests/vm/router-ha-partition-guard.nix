{
  self,
  lib,
  pkgs,
  enablePartitionGuard ? true,
}:

# Multi-node VM acceptance test for services.router-ha.partitionGuard (router-yhk).
# Cuts VRRP (ip protocol 112) on the LAN interface (eth2) between two healthy
# routers while the out-of-band management/sync path (eth3) remains up:
#   - With partitionGuard.enable = true: router2 detects router1 is still MASTER,
#     refuses WAN takeover (router1 remains the sole WAN owner), enters FAULT safe
#     mode, logs a PARTITION GUARD alert, and cleanly returns to BACKUP + elects
#     normally once VRRP is restored.
#   - With enablePartitionGuard = false (mutation proof): cutting VRRP reproduces
#     dual WAN ownership (both routers hold 198.51.100.50 simultaneously).
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) isp mkRouter;

  pairModule =
    {
      lanIp,
      peerLanIp,
      mgmtLocalIp,
      mgmtPeerIp,
    }:
    { pkgs, ... }:
    {
      services.router-ha = {
        unicastPeers = [ peerLanIp ];
        unicastSrcIp = lanIp;
        pairStatus = {
          enable = true;
          interface = "eth3";
          bindAddress = mgmtLocalIp;
          peerAddress = mgmtPeerIp;
        };
        partitionGuard.enable = enablePartitionGuard;
      };

      environment.systemPackages = [
        pkgs.curl
        pkgs.nftables
        self.packages.${pkgs.stdenv.hostPlatform.system}.routerctl
      ];
    };
in
mkRouterTest {
  name = if enablePartitionGuard then "router-ha-partition-guard" else "router-ha-partition-guard-mutation";

  nodes = {
    inherit isp;

    router1 = mkRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
      mgmtAddress = "192.168.100.1/24";
      extraModule = pairModule {
        lanIp = "10.0.10.2";
        peerLanIp = "10.0.10.3";
        mgmtLocalIp = "192.168.100.1";
        mgmtPeerIp = "192.168.100.2";
      };
    };

    router2 = mkRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
      mgmtAddress = "192.168.100.2/24";
      extraModule = pairModule {
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        mgmtLocalIp = "192.168.100.2";
        mgmtPeerIp = "192.168.100.1";
      };
    };
  };

  testScript = ''
    ${lib.optionalString enablePartitionGuard "import json"}

    start_all()
    isp.wait_for_unit("dnsmasq.service")
    for r in (router1, router2):
        r.wait_until_succeeds("systemctl is-active keepalived.service", timeout=60)
        r.wait_until_succeeds("systemctl is-active router-ha-pair-status.service", timeout=60)

    def role_of(node):
        return node.succeed("cat /run/router-ha/role 2>/dev/null || echo none").strip()

    def has_wan_ip(node):
        rc, _ = node.execute("ip -4 addr show dev eth1 | grep -q '198.51.100.50/'")
        return rc == 0

    def has_vip(node):
        rc, _ = node.execute("ip -4 addr show dev eth2 | grep -q '10.0.10.1/'")
        return rc == 0

    # Wait for initial steady state: router1 MASTER with WAN, router2 BACKUP without WAN.
    router1.wait_until_succeeds("test \"$(cat /run/router-ha/role 2>/dev/null)\" = master")
    router2.wait_until_succeeds("test \"$(cat /run/router-ha/role 2>/dev/null)\" = backup")
    router1.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q '198.51.100.50/'")
    assert not has_wan_ip(router2), "router2 must not hold WAN IP while BACKUP"

    # Verify out-of-band pairStatus works over eth3 before cutting LAN VRRP.
    router2.wait_until_succeeds("curl -fsS http://192.168.100.1:9198/v1/ha | jq -e '.vrrp.role == \"master\"'")

    # Cut VRRP (ip protocol 112) bidirectionally on eth2 egress so neither node's
    # NIC receives VRRP adverts (simulating a real switch/VLAN cut), while eth3 stays up.
    for r in (router1, router2):
        r.succeed(
            "nft add table inet vrrp_cut && "
            "nft 'add chain inet vrrp_cut output { type filter hook output priority -10; }' && "
            "nft add rule inet vrrp_cut output oifname \"eth2\" ip protocol 112 drop"
        )

    ${if enablePartitionGuard then ''
      # With partitionGuard enabled: router2 attempts promotion, detects router1 is still
      # MASTER over eth3, refuses WAN takeover, enters FAULT safe mode, and logs an alert.
      router2.wait_until_succeeds("test -f /run/router-ha/partition-guard", timeout=30)
      router2.wait_until_succeeds("test \"$(cat /run/router-ha/role 2>/dev/null)\" = fault", timeout=30)

      # Assert exactly one WAN owner (router1) and router2 has neither WAN IP nor VIP
      # (keepalived's router_ha_partition_guard vrrp_script withdraws the VIP on its next tick).
      router2.wait_until_succeeds("! ip -4 addr show dev eth2 | grep -q '10.0.10.1/'", timeout=15)
      assert has_wan_ip(router1), "router1 must remain the sole WAN owner during partition"
      assert not has_wan_ip(router2), "router2 must NOT raise WAN while partition guard is active"
      assert not has_vip(router2), "router2 must NOT hold VIP while in FAULT safe mode"

      # Assert routerctl exposes partition_guard_active and journald logged the alert.
      ha_json = json.loads(router2.succeed("routerctl ha --json"))
      assert ha_json["vrrp"]["partition_guard_active"] is True, f"expected partition_guard_active=True, got {ha_json}"
      router2.succeed("journalctl -t router-ha --no-pager | grep -q 'PARTITION GUARD'")

      # Restore VRRP on eth2 and assert clean automatic recovery to BACKUP.
      for r in (router1, router2):
          r.succeed("nft delete table inet vrrp_cut")
      router2.wait_until_succeeds("test ! -f /run/router-ha/partition-guard", timeout=30)
      router2.wait_until_succeeds("test \"$(cat /run/router-ha/role 2>/dev/null)\" = backup", timeout=30)
      assert has_wan_ip(router1) and not has_wan_ip(router2)

      # Prove clean re-election on a real failover after partition recovery.
      router1.succeed("systemctl stop keepalived.service")
      router2.wait_until_succeeds("test \"$(cat /run/router-ha/role 2>/dev/null)\" = master", timeout=30)
      router2.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q '198.51.100.50/'", timeout=30)
      assert not has_wan_ip(router1), "router1 must release WAN when demoted"
    '' else ''
      # Mutation proof without partitionGuard: cutting VRRP reproduces dual WAN ownership!
      router2.wait_until_succeeds("test \"$(cat /run/router-ha/role 2>/dev/null)\" = master", timeout=30)
      router2.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q '198.51.100.50/'", timeout=30)
      assert has_wan_ip(router1) and has_wan_ip(router2), "mutation must reproduce dual WAN ownership"
    ''}
  '';
}
