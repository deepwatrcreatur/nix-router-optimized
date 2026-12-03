{
  self,
  lib,
  pkgs,
}:

# Multi-node VM acceptance test for service HA classification and preferred-node
# services (router-avh):
#   - `demo-pangolin.service` is classified as `preferred-node-only` on `router1`
#     (representing stateful services like Pangolin/gerbil whose DB and WireGuard
#     key live on one node).
#   - While both nodes are up, `routerctl ha --pair --json` on `router2` reports
#     `demo-pangolin` as `available = true` and `/metrics` reports
#     `router_ha_preferred_node_service_up{service="demo-pangolin",preferred_node="router1"} 1`.
#   - When `router1` fails (`crash()`), `router2` takes over MASTER (gateway-HA
#     continues), and `routerctl ha --pair --json` on `router2` reports
#     `demo-pangolin` as `available = false` (`preferred_node_service_unavailable`)
#     and `/metrics` reports `router_ha_preferred_node_service_up ... 0`.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) isp mkRouter;

  pairModule =
    {
      hostName,
      lanIp,
      peerLanIp,
      mgmtLocalIp,
      mgmtPeerIp,
      runPreferredService ? false,
    }:
    { pkgs, ... }:
    {
      networking.hostName = hostName;

      services.router-ha = {
        unicastPeers = [ peerLanIp ];
        unicastSrcIp = lanIp;
        pairStatus = {
          enable = true;
          interface = "eth3";
          bindAddress = mgmtLocalIp;
          peerAddress = mgmtPeerIp;
        };
        serviceClasses = lib.mkIf runPreferredService {
          demo-pangolin = {
            haClass = "preferred-node-only";
            unit = "demo-pangolin.service";
            preferredNode = "router1";
            description = "Simulated preferred-node-only service pinned to router1";
          };
        };
      };

      systemd.services.demo-pangolin = lib.mkIf runPreferredService {
        description = "Simulated preferred-node-only service (Pangolin/gerbil)";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };

      environment.systemPackages = [
        pkgs.curl
        self.packages.${pkgs.stdenv.hostPlatform.system}.routerctl
      ];
    };
in
mkRouterTest {
  name = "router-ha-service-classes";

  nodes = {
    inherit isp;

    router1 = mkRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
      mgmtAddress = "192.168.100.1/24";
      extraModule = pairModule {
        hostName = "router1";
        lanIp = "10.0.10.2";
        peerLanIp = "10.0.10.3";
        mgmtLocalIp = "192.168.100.1";
        mgmtPeerIp = "192.168.100.2";
        runPreferredService = true;
      };
    };

    router2 = mkRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
      mgmtAddress = "192.168.100.2/24";
      extraModule = pairModule {
        hostName = "router2";
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        mgmtLocalIp = "192.168.100.2";
        mgmtPeerIp = "192.168.100.1";
        runPreferredService = false;
      };
    };
  };

  testScript = ''
    import json

    start_all()
    isp.wait_for_unit("dnsmasq.service")
    router1.wait_for_unit("demo-pangolin.service")
    for r in (router1, router2):
        r.wait_until_succeeds("systemctl is-active keepalived.service", timeout=60)
        r.wait_until_succeeds("systemctl is-active router-ha-pair-status.service", timeout=60)

    router1.wait_until_succeeds("grep -qx master /run/router-ha/role", timeout=60)
    router2.wait_until_succeeds("grep -qx backup /run/router-ha/role", timeout=60)

    # While router1 is healthy, router2 sees demo-pangolin as preferred-node-only and available.
    pair_ok = json.loads(router2.succeed("routerctl ha --pair --json"))
    svc_ok = pair_ok["services"]["demo-pangolin"]
    assert svc_ok["ha_class"] == "preferred-node-only", svc_ok
    assert svc_ok["preferred_node"] == "router1", svc_ok
    assert svc_ok["available"] is True, svc_ok
    assert "preferred_node_service_unavailable" not in pair_ok["reasons"], pair_ok

    metrics_ok = router2.succeed("curl -fsS http://192.168.100.2:9198/metrics")
    assert 'router_ha_preferred_node_service_up{service="demo-pangolin",preferred_node="router1"} 1' in metrics_ok, metrics_ok

    # Crash router1: router2 takes over MASTER, and demo-pangolin must be reported unavailable.
    router1.crash()
    router2.wait_until_succeeds("grep -qx master /run/router-ha/role", timeout=30)

    pair_down = json.loads(router2.succeed("routerctl ha --pair --json"))
    svc_down = pair_down["services"]["demo-pangolin"]
    assert svc_down["available"] is False, svc_down
    assert "preferred_node_service_unavailable" in pair_down["reasons"], pair_down

    metrics_down = router2.succeed("curl -fsS http://192.168.100.2:9198/metrics")
    assert 'router_ha_preferred_node_service_up{service="demo-pangolin",preferred_node="router1"} 0' in metrics_down, metrics_down

    # Human-readable output must list the Services section cleanly.
    out = router2.succeed("routerctl ha --pair")
    assert "demo-pangolin" in out and "preferred-node-only" in out and "unavailable" in out, out
  '';
}
