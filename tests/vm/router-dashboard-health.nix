{
  self,
  lib,
  pkgs,
}:

# The Overview health strip and the Clients page, against real data: a DHCP
# client, the kernel neighbour table and a local Prometheus. The state must
# turn amber when a monitored unit stops and red when the gateway goes away.
# The activity feed must show a failed unit and a link going down.
# The network map must follow the gateway going away.
# The history charts read the same Prometheus, with a blackbox ICMP probe.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };
  # A Synology OUI, so the vendor comes from the hwdata list; QEMU's default
  # 52:54:00 MACs are locally administered and are never looked up.
  clientMac = "00:11:32:00:00:42";
  upstreamMac = "02:00:00:00:00:01";
in
mkRouterTest {
  name = "router-dashboard-health";

  nodes = {
    wanSimulator = {
      virtualisation.vlans = [ 1 ];
      networking = {
        useNetworkd = true;
        firewall.enable = false;
      };
      systemd.network.networks."10-wan" = {
        matchConfig.Name = "eth1";
        linkConfig.MACAddress = upstreamMac;
        address = [ "198.51.100.1/24" ];
      };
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

      services.router-firewall = {
        enable = true;
        wanInterfaces = [ "eth1" ];
        lanInterfaces = [ "eth2" ];
      };

      # WHY: the dashboard reads Kea and Technitium leases; router-dhcp's
      # networkd DHCP server keeps its leases where the dashboard does not look.
      services.router-kea = {
        enable = true;
        exporter.enable = false;
        dhcp4 = {
          interfaces = [ "eth2" ];
          subnet = "10.0.10.0/24";
          gatewayAddress = "10.0.10.1";
          poolRanges = [ { start = "10.0.10.100"; end = "10.0.10.199"; } ];
        };
      };

      services.prometheus = {
        enable = true;
        globalConfig.scrape_interval = "5s";
        exporters.node.enable = true;
        # The same exporter and job shape router.monitoring.blackbox emits,
        # which the gateway history charts read.
        exporters.blackbox = {
          enable = true;
          enableConfigCheck = false;
          configFile = pkgs.writeText "blackbox.json" (builtins.toJSON {
            modules.icmp = {
              prober = "icmp";
              timeout = "3s";
              icmp.preferred_ip_protocol = "ip4";
            };
          });
        };
        scrapeConfigs = [
          {
            job_name = "node";
            static_configs = [{ targets = [ "127.0.0.1:9100" ]; }];
          }
          {
            job_name = "blackbox-icmp";
            metrics_path = "/probe";
            params.module = [ "icmp" ];
            static_configs = [
              {
                targets = [ "198.51.100.1" ];
                labels.friendly_name = "Upstream";
              }
              {
                # Nothing answers here: its timeouts must not read as latency.
                targets = [ "198.51.100.99" ];
                labels.friendly_name = "Silent";
              }
            ];
            relabel_configs = [
              { source_labels = [ "__address__" ]; target_label = "__param_target"; }
              { source_labels = [ "__param_target" ]; target_label = "instance"; }
              { target_label = "__address__"; replacement = "127.0.0.1:9115"; }
            ];
          }
        ];
      };

      # A unit the test starts to make it fail, for the activity feed.
      systemd.services.health-probe-fail = {
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.coreutils}/bin/false";
        };
      };

      # A monitored unit the test can stop to turn the state amber.
      systemd.services.health-probe-dummy = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      };

      services.router-dashboard = {
        enable = true;
        services = [ "nftables" "health-probe-dummy" ];
        gatewayHealth.targets = [ { name = "Upstream"; host = "198.51.100.1"; } ];
        clients.hiddenMacAddresses = [ upstreamMac ];
        topology = {
          observer = "router";
          nodes = {
            upstream = { kind = "internet"; address = "198.51.100.1"; };
            wan-switch = { kind = "switch"; managed = false; uplink.node = "upstream"; };
            router = {
              kind = "router";
              uplink = { node = "wan-switch"; ownPort.name = "eth1"; };
            };
            # Nothing has these addresses, so the switch before them reads as off.
            desk-switch = { kind = "switch"; managed = false; uplink.node = "router"; };
            desk-a = { address = "10.0.10.250"; uplink.node = "desk-switch"; };
            desk-b = { address = "10.0.10.251"; uplink.node = "desk-switch"; };
          };
        };
      };

      environment.systemPackages = [ pkgs.curl ];
    };

    # The node name is the hostname the client sends in its DHCP request.
    lanclient = {
      virtualisation.vlans = [ 2 ];
      networking = {
        useNetworkd = true;
        firewall.enable = false;
      };
      systemd.network.networks."10-lan" = {
        matchConfig.Name = "eth1";
        linkConfig.MACAddress = clientMac;
        networkConfig.DHCP = "ipv4";
        dhcpV4Config.SendHostname = true;
      };
    };
  };

  testScript = ''
    import json
    import time

    def api(path):
        return json.loads(router.succeed(f"curl -sf 'http://127.0.0.1:8888{path}'"))

    def wait_for(path, predicate, what, timeout=180):
        deadline = time.time() + timeout
        while True:
            # Keep the client's neighbour entry confirmed (REACHABLE, not STALE).
            lanclient.execute("ping -c 1 -W 1 10.0.10.1")
            data = api(path)
            if predicate(data):
                return data
            if time.time() > deadline:
                raise Exception(f"{path}: timed out waiting for {what}: {json.dumps(data)[:3000]}")
            time.sleep(3)

    def client_entry(data, mac):
        return next((c for c in data.get("clients", []) if c["mac"] == mac), None)

    start_all()
    router.wait_for_unit("router-dashboard.service")
    router.wait_for_unit("prometheus.service")
    router.wait_for_unit("health-probe-dummy.service")
    router.wait_for_unit("kea-dhcp4-server.service")
    lanclient.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 10.0.10.'")
    client_ip = lanclient.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1").strip()
    lanclient.succeed("ping -c 2 10.0.10.1")
    router.succeed("ping -c 2 198.51.100.1")

    with subtest("page serves the strip and the Clients tab"):
        page = router.succeed("curl -sf http://127.0.0.1:8888/")
        # GOTCHA: no `grep -q` after curl; it exits at the first match and the
        # broken pipe then fails curl at random.
        assert 'id="health-strip"' in page and 'data-dashboard-tab="clients"' in page, page[:500]
        router.succeed("curl -sf http://127.0.0.1:8888/js/widgets/health-strip.js | grep 'class HealthStrip' >/dev/null")
        router.succeed("curl -sf http://127.0.0.1:8888/js/widgets/clients-widget.js | grep 'class ClientsWidget' >/dev/null")

    with subtest("clients joins the lease, the neighbour entry and the vendor"):
        def lan_client_ready(data):
            entry = client_entry(data, "${clientMac}")
            return entry is not None and entry["presence"] == "online" and entry["lease"] is not None
        data = wait_for("/api/clients", lan_client_ready, "the LAN client")
        entry = client_entry(data, "${clientMac}")
        assert entry["ipv4"] == [client_ip], entry
        assert entry["name"] == "lanclient" and entry["nameSource"] == "lease", entry
        assert entry["vendor"] == "Synology Incorporated", entry
        assert entry["network"] == "lan" and entry["device"] == "eth2", entry
        assert entry["role"] == "client" and not entry["hidden"], entry
        assert data["vendorDatabase"] is True, data

        upstream = client_entry(data, "${upstreamMac}")
        assert upstream is not None, data
        assert upstream["role"] == "infrastructure" and upstream["hidden"], upstream
        assert upstream["vendor"] == "Private (randomised MAC)", upstream

    with subtest("the background sampler records first and last seen"):
        data = wait_for(
            "/api/clients",
            lambda d: (client_entry(d, "${clientMac}") or {}).get("lastSeen") is not None,
            "lastSeen for the LAN client",
            timeout=150,
        )
        router.succeed("test -s /var/lib/router-dashboard/clients-seen.json")
        router.succeed("grep -q '${clientMac}' /var/lib/router-dashboard/clients-seen.json")

    with subtest("summary is green with real figures"):
        summary = wait_for(
            "/api/health/summary",
            lambda d: d["state"] == "green" and d["prometheus"]["available"] and d["prometheus"]["clientTrend"],
            "a green summary with Prometheus figures",
        )
        assert summary["headline"] == "All systems nominal", summary
        assert summary["wan"]["state"] == "up" and summary["wan"]["gateway"]["status"] == "up", summary
        assert summary["clients"]["active"] >= 1, summary
        assert summary["services"]["monitored"] == 2 and summary["services"]["problemCount"] == 0, summary
        assert summary["prometheus"]["alerts24h"] == 0, summary
        assert "availability30d" in summary["prometheus"], summary

    with subtest("a stopped monitored unit turns the state amber"):
        router.succeed("systemctl stop health-probe-dummy.service")
        summary = wait_for("/api/health/summary", lambda d: d["state"] == "amber", "amber")
        assert summary["headline"] == "health-probe-dummy is inactive", summary
        assert summary["services"]["problemCount"] == 1, summary
        router.succeed("systemctl start health-probe-dummy.service")
        wait_for("/api/health/summary", lambda d: d["state"] == "green", "green again")

    def map_states(d):
        return {n["id"]: n["state"] for n in d["nodes"]}

    with subtest("the network map judges the declared wiring"):
        router.succeed("curl -sf http://127.0.0.1:8888/js/config.js | grep 'topology: true' >/dev/null")
        router.succeed("curl -sf http://127.0.0.1:8888/js/widgets/topology-widget.js | grep 'class TopologyWidget' >/dev/null")
        topology = wait_for(
            "/api/topology",
            lambda d: d["available"] and map_states(d)["desk-switch"] == "down",
            "the silent desk switch",
        )
        assert map_states(topology) == {
            "upstream": "up", "wan-switch": "up", "router": "up",
            "desk-switch": "down", "desk-a": "unreachable", "desk-b": "unreachable",
        }, topology
        assert topology["portsAvailable"] and not topology["stale"], topology

    with subtest("history charts come from Prometheus through fixed queries"):
        router.wait_for_unit("prometheus-blackbox-exporter.service")
        router.succeed("curl -sf http://127.0.0.1:8888/js/widgets/history-chart-widget.js | grep 'class HistoryChartWidget' >/dev/null")
        # Traffic across the WAN for the throughput chart.
        router.succeed("ping -c 30 -i 0.2 -s 1400 198.51.100.1")

        def has_points(d, minimum=1):
            return d.get("available") and d["series"] and all(len(s["points"]) >= minimum for s in d["series"])

        clients_chart = wait_for("/api/charts?chart=clients&range=1h", has_points, "client history")
        assert clients_chart["step"] == 60 and clients_chart["unit"] == "count", clients_chart
        assert max(v for _, v in clients_chart["series"][0]["points"]) >= 1, clients_chart

        wan = wait_for(
            "/api/charts?chart=wan-throughput&range=1h",
            lambda d: has_points(d) and all(max(v for _, v in s["points"]) > 0 for s in d["series"]),
            "WAN throughput in both directions",
        )
        assert wan["devices"] == ["eth1"], wan
        assert sorted(s["name"] for s in wan["series"]) == ["Download", "Upload"], wan

        loss = wait_for(
            "/api/charts?chart=gateway-loss&range=1h",
            lambda d: d.get("available") and {s["name"] for s in d["series"]} == {"Upstream", "Silent"},
            "loss for both probes",
        )
        by_name = {s["name"]: s["points"] for s in loss["series"]}
        assert all(v == 0 for _, v in by_name["Upstream"]), loss
        assert by_name["Silent"] and all(v == 100 for _, v in by_name["Silent"]), loss
        latency = wait_for("/api/charts?chart=gateway-latency&range=1h", has_points, "gateway latency")
        # Only successful probes count, so the silent target has no latency at all.
        assert [s["name"] for s in latency["series"]] == ["Upstream"], latency
        assert latency["unit"] == "ms", latency
        assert all(v < 1000 for _, v in latency["series"][0]["points"]), latency

        week = api("/api/charts?chart=clients&range=7d")
        assert week["step"] == 3600 and week["end"] - week["start"] == 7 * 86400, week

        # Only named charts and ranges; PromQL from the request is refused.
        for bad in ("chart=clients&query=up", "chart=sum(up)", "chart=clients&range=30d"):
            code = router.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' 'http://127.0.0.1:8888/api/charts?{bad}'").strip()
            assert code == "400", (bad, code)

    with subtest("losing the gateway turns the state red"):
        wanSimulator.succeed("ip link set eth1 down")
        summary = wait_for("/api/health/summary", lambda d: d["state"] == "red", "red")
        assert summary["headline"] == "Gateway 198.51.100.1 is not answering", summary
        assert "WAN unreachable: no upstream target answers" in summary["reasons"], summary
        assert summary["wan"]["state"] == "down", summary
        topology = wait_for("/api/topology", lambda d: map_states(d)["upstream"] == "down", "the gateway down on the map")
        # The router's own cable still has link, so its switch is not blamed.
        assert map_states(topology)["wan-switch"] == "unknown", topology

    with subtest("the activity feed shows a unit failure and a link going down"):
        router.fail("systemctl start health-probe-fail.service")
        # Last, because the LAN client stops answering once its link is down.
        router.succeed("ip link set eth2 down")

        def has_events(d):
            kinds = {(e["kind"], e["title"]) for e in d.get("events", [])}
            return ("unit-failed", "health-probe-fail.service failed") in kinds and ("link-down", "eth2 link down") in kinds

        feed = wait_for("/api/events?hours=1", has_events, "the unit failure and the link-down")
        assert feed["available"], feed
        failed = next(e for e in feed["events"] if e["kind"] == "unit-failed")
        assert failed["severity"] == "E" and failed["detail"] == "result: exit-code", failed
        down = next(e for e in feed["events"] if e["kind"] == "link-down")
        assert down["severity"] == "W" and down["interface"] == "eth2", down
        assert feed["counts"]["E"] >= 1 and feed["counts"]["W"] >= 1, feed
        assert [e["ts"] for e in feed["events"]] == sorted((e["ts"] for e in feed["events"]), reverse=True), feed

        # The browser picks a window and a limit, never journal matches.
        for bad in ("match=_SYSTEMD_UNIT=sshd.service", "hours=1000", "limit=0"):
            code = router.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' 'http://127.0.0.1:8888/api/events?{bad}'").strip()
            assert code == "400", (bad, code)
  '';
}
