{
  self,
  lib,
  pkgs,
}:

# Multi-node VM acceptance test for HA observability (router-se3):
#   - Structured journald JSON events (SYSLOG_IDENTIFIER=router-ha-event)
#   - WAN health probes with per-target RTT/loss and IPv6-only upstream loss
#     (requireAllFamilies = true) recording yield reason `wan_ipv6_loss`
#   - Per-family (IPv4/IPv6) lease, PD, and forwarding-recovered timestamps
#   - `routerctl ha history --json` and `GET /metrics` Prometheus exposition
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) isp mkRouter;

  obsModule =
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
        wan.healthCheck = {
          enable = true;
          targets = [
            "198.51.100.1"
            "2001:db8:1::1"
          ];
          requireAllFamilies = true;
          interval = 1;
          timeoutMs = 500;
          failures = 2;
          startupGraceSec = 5;
          retryAfterSec = null;
        };
        pairStatus = {
          enable = true;
          interface = "eth3";
          bindAddress = mgmtLocalIp;
          peerAddress = mgmtPeerIp;
        };
      };

      environment.systemPackages = [
        pkgs.curl
        pkgs.iproute2
        pkgs.nftables
        self.packages.${pkgs.stdenv.hostPlatform.system}.routerctl
      ];
    };
in
mkRouterTest {
  name = "router-ha-observability";

  nodes = {
    inherit isp;

    router1 = mkRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
      mgmtAddress = "192.168.100.1/24";
      extraModule = obsModule {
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
      extraModule = obsModule {
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        mgmtLocalIp = "192.168.100.2";
        mgmtPeerIp = "192.168.100.1";
      };
    };
  };

  testScript = ''
    import json

    start_all()
    isp.wait_for_unit("dnsmasq.service")
    isp.wait_for_unit("kea-dhcp6-server.service")
    isp.wait_for_unit("radvd.service")
    for r in (router1, router2):
        r.wait_until_succeeds("systemctl is-active keepalived.service", timeout=60)
        r.wait_until_succeeds("systemctl is-active router-ha-pair-status.service", timeout=60)

    def get_history(node):
        return json.loads(node.succeed("routerctl ha history --json"))["events"]

    # Wait for router1 to elect MASTER and recover both IPv4 lease and IPv6 PD.
    router1.wait_until_succeeds("grep -qx master /run/router-ha/role", timeout=60)
    router2.wait_until_succeeds("grep -qx backup /run/router-ha/role", timeout=60)
    router1.wait_until_succeeds("test -f /run/router-ha/recovery.json", timeout=60)
    router1.wait_until_succeeds(
        "jq -e '.ipv4.forwarding_recovered_timestamp != null and .ipv6.forwarding_recovered_timestamp != null' /run/router-ha/recovery.json",
        timeout=90,
    )

    # Wait for WAN health probes (after startupGraceSec=5) to populate /run/router-ha/wan-probe.json.
    router1.wait_until_succeeds(
        "jq -e '.targets | length == 2 and all(.[]; .loss == 0 and .rtt_seconds != null)' /run/router-ha/wan-probe.json",
        timeout=30,
    )

    # Verify /metrics on router1 exposes RTT, loss, recovery, and peer reachability.
    metrics1 = router1.succeed("curl -fsS http://192.168.100.1:9198/metrics")
    for expected in (
        'router_ha_vrrp_role{role="master"} 1',
        "router_ha_dual_master 0",
        "router_ha_peer_reachable 1",
        'router_ha_wan_probe_loss_ratio{target="198.51.100.1",family="ipv4"} 0',
        'router_ha_wan_probe_loss_ratio{target="2001:db8:1::1",family="ipv6"} 0',
        'router_ha_wan_probe_rtt_seconds{target="198.51.100.1",family="ipv4"}',
        'router_ha_wan_probe_rtt_seconds{target="2001:db8:1::1",family="ipv6"}',
        'router_ha_forwarding_recovered_timestamp_seconds{family="ipv4"}',
        'router_ha_forwarding_recovered_timestamp_seconds{family="ipv6"}',
    ):
        assert expected in metrics1, f"missing metric {expected!r} in:\n{metrics1}"

    # Inject IPv6-only upstream loss on router1's WAN (eth1) while IPv4 remains reachable,
    # plus 20ms netem delay on eth1 to exercise RTT measurement under latency.
    router1.succeed("tc qdisc replace dev eth1 root netem delay 20ms")
    router1.succeed(
        "nft add table inet v6_upstream_loss && "
        "nft 'add chain inet v6_upstream_loss output { type filter hook output priority -10; }' && "
        "nft add rule inet v6_upstream_loss output oifname \"eth1\" icmpv6 type echo-request drop"
    )

    # router1 must yield with reason `wan_ipv6_loss`, pin priority, and hand MASTER to router2.
    router1.wait_until_succeeds("grep -qx 1 /run/router-ha/wan-penalty", timeout=30)
    router1.wait_until_succeeds("grep -qx wan_ipv6_loss /run/router-ha/wan-yield-reason", timeout=15)
    router2.wait_until_succeeds("grep -qx master /run/router-ha/role", timeout=30)

    # Verify router1's structured HA history records the exact yield reason.
    hist1 = get_history(router1)
    assert any(
        ev.get("event") == "wan_yield" and ev.get("reason") == "wan_ipv6_loss"
        for ev in hist1
    ), f"expected wan_yield with reason=wan_ipv6_loss in router1 history, got: {hist1}"
    assert any(
        ev.get("event") == "vrrp_transition" and ev.get("reason") == "wan_ipv6_loss"
        for ev in hist1
    ), f"expected vrrp_transition with reason=wan_ipv6_loss in router1 history, got: {hist1}"

    # Verify router1's /metrics reflects wan_pinned=1 and IPv6 loss=1 while IPv4 loss=0.
    metrics1_after = router1.succeed("curl -fsS http://192.168.100.1:9198/metrics")
    assert "router_ha_wan_pinned 1" in metrics1_after, metrics1_after
    assert 'router_ha_wan_probe_loss_ratio{target="2001:db8:1::1",family="ipv6"} 1' in metrics1_after, metrics1_after
    assert 'router_ha_wan_probe_loss_ratio{target="198.51.100.1",family="ipv4"} 0' in metrics1_after, metrics1_after

    # Verify router2 records per-family (IPv4 + IPv6) lease, PD, and forwarding recovery.
    router2.wait_until_succeeds(
        "jq -e '.ipv4.forwarding_recovered_timestamp != null and .ipv6.forwarding_recovered_timestamp != null and .pd_prefix_count >= 1' /run/router-ha/recovery.json",
        timeout=90,
    )
    hist2 = get_history(router2)
    assert any(ev.get("event") == "wan_lease" and ev.get("family") == "ipv4" for ev in hist2), hist2
    assert any(ev.get("event") == "wan_pd" and ev.get("family") == "ipv6" for ev in hist2), hist2
    assert any(ev.get("event") == "forwarding_recovered" and ev.get("family") == "ipv4" for ev in hist2), hist2
    assert any(ev.get("event") == "forwarding_recovered" and ev.get("family") == "ipv6" for ev in hist2), hist2

    # Human-readable `routerctl ha history` must also succeed cleanly.
    router2.succeed("routerctl ha history --limit 10 | grep -q 'forwarding_recovered'")
  '';
}
