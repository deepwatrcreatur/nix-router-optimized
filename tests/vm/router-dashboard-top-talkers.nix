{
  self,
  lib,
  pkgs,
}:

# Top talkers: a LAN client's iperf3 traffic to a WAN peer, forwarded through
# the router's flowtable fast path, is counted for the client's MAC, and the
# dashboard ranks it. A reload of nftables (which flushes the whole ruleset)
# brings the accounting table back without losing the 24h totals.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };
in
mkRouterTest {
  name = "router-dashboard-top-talkers";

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
      virtualisation.memorySize = 1536;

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

      # The flowtable is on by default; the accounting has to see the
      # flows it offloads.
      services.router-firewall = {
        enable = true;
        wanInterfaces = [ "eth1" ];
        lanInterfaces = [ "eth2" ];
        enableIpv4Masquerade = true;
      };

      services.router-dashboard = {
        enable = true;
        topTalkers.enable = true;
      };

      environment.systemPackages = [ pkgs.curl pkgs.conntrack-tools pkgs.jq ];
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
    import json

    MB = 1000 * 1000

    def api(path):
        return json.loads(router.succeed(f"curl -sf 'http://127.0.0.1:8888{path}'"))

    def set_bytes(direction, mac):
        data = json.loads(router.succeed(f"nft -j list set netdev router-accounting {direction}"))
        for item in data["nftables"]:
            for element in item.get("set", {}).get("elem", []):
                inner = element.get("elem", {})
                if inner.get("val") == mac:
                    return inner["counter"]["bytes"]
        return 0

    def counter_bytes(name):
        data = json.loads(router.succeed(f"nft -j list counter netdev router-accounting {name}"))
        return next(item["counter"]["bytes"] for item in data["nftables"] if "counter" in item)

    start_all()
    wanPeer.wait_for_unit("iperf3.service")
    router.wait_for_unit("router-firewall-flowtable.service")
    router.wait_for_unit("router-dashboard-accounting.service")
    router.wait_for_unit("router-dashboard.service")
    router.wait_for_open_port(8888)
    client.wait_until_succeeds("ping -c1 -W1 198.51.100.1", timeout=60)
    mac = client.succeed("cat /sys/class/net/eth1/address").strip()

    with subtest("the card is on the Clients page and the API is on"):
        config_js = router.succeed("curl -sf http://127.0.0.1:8888/js/config.js")
        assert "topTalkersEnabled: true" in config_js, config_js
        router.succeed("curl -sf http://127.0.0.1:8888/ | grep -q top-talkers-widget.js")
        router.succeed("nft list chain netdev router-accounting lan_ingress | grep -q 'device \"eth2\"'")
        # The first sample is a baseline; wait for it so the test traffic counts.
        router.wait_until_succeeds("curl -sf 'http://127.0.0.1:8888/api/top-talkers' | jq -e '.since != null'", timeout=120)

    with subtest("offloaded LAN traffic is counted for the client's MAC"):
        client.succeed("iperf3 -c 198.51.100.1 -n 40M")
        client.succeed("iperf3 -c 198.51.100.1 -R -n 60M")
        # A longer download, to catch the flow in the fast path while it runs.
        client.succeed("iperf3 -c 198.51.100.1 -R -t 8 >/tmp/offload.log 2>&1 &")
        router.wait_until_succeeds("conntrack -L 2>/dev/null | grep -q OFFLOAD", timeout=20)
        client.wait_until_succeeds("grep -q 'iperf Done' /tmp/offload.log", timeout=30)
        up, down = set_bytes("up", mac), set_bytes("down", mac)
        print(f"client {mac}: up {up} down {down}")
        assert up >= 40 * MB, f"upload of {up} bytes is short of the 40 MB sent"
        assert down >= 60 * MB, f"download of {down} bytes is short of the 60 MB received"
        assert counter_bytes("unattributed_up") < MB, "the client's traffic should not be unattributed"

    with subtest("traffic with the router counts for the host"):
        before = set_bytes("down", mac)
        router.succeed("ping -c 20 -i 0.2 -s 1400 10.0.10.50")
        assert set_bytes("down", mac) - before >= 20 * 1400, "pings from the router should count as the client's download"

    with subtest("multicast from the client is not counted"):
        before = set_bytes("up", mac)
        client.succeed("ping -c 10 -i 0.2 -s 1000 -b 10.0.10.255 || true")
        client.succeed("ping -c 10 -i 0.2 -s 1000 -t 1 224.0.0.1 || true")
        assert set_bytes("up", mac) - before < 1000, "broadcast or multicast pings were counted as upload"

    with subtest("the dashboard ranks the client"):
        router.wait_until_succeeds(
            "curl -sf 'http://127.0.0.1:8888/api/top-talkers' | "
            f"jq -e '.hosts[0].mac == \"{mac}\" and .hosts[0].down >= {60 * MB}'",
            timeout=150,
        )
        ranked = api("/api/top-talkers")["hosts"][0]
        assert ranked["up"] >= 40 * MB, ranked
        router.fail("curl -sf 'http://127.0.0.1:8888/api/top-talkers?limit=0'")
        router.fail("curl -sf 'http://127.0.0.1:8888/api/top-talkers?hours=25'")

    with subtest("an nftables reload restores the table and keeps the totals"):
        router.succeed("systemctl reload nftables.service")
        router.wait_until_succeeds("nft list table netdev router-accounting")
        assert set_bytes("down", mac) < MB, "the reload should have recreated the table"
        client.succeed("iperf3 -c 198.51.100.1 -R -n 10M")
        router.wait_until_succeeds(
            "curl -sf 'http://127.0.0.1:8888/api/top-talkers' | "
            f"jq -e '.hosts[0].down >= {70 * MB}'",
            timeout=150,
        )

    with subtest("stopping the unit removes the table"):
        router.succeed("systemctl stop router-dashboard-accounting.service")
        router.fail("nft list table netdev router-accounting")
        # And a second stop, with the table gone, still succeeds.
        router.succeed("systemctl start router-dashboard-accounting.service")
        router.succeed("nft delete table netdev router-accounting")
        router.succeed("systemctl stop router-dashboard-accounting.service")
  '';
}
