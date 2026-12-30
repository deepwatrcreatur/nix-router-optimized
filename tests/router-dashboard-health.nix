{
  self,
  eval,
  lib,
  pkgs,
  ...
}:

let
  dashboardIndex = builtins.readFile ../modules/router-dashboard/index.html;
  dashboardMain = builtins.readFile ../modules/router-dashboard/js/main.js;
  envOf = config: config.systemd.services.router-dashboard.environment;
  baseRouter = {
    services.router-networking = {
      enable = true;
      wan.device = "eth0";
    };
    services.router-dashboard.enable = true;
  };
in
{
  router-dashboard-health-clients-unit-tests = pkgs.runCommand "router-dashboard-health-clients-unit-tests" {
    nativeBuildInputs = [ pkgs.python3 ];
  } ''
    cp ${self}/modules/router-dashboard/api/server.py server.py
    cp ${self}/modules/router-dashboard/api/test_health_clients.py test_health_clients.py
    cp ${self}/modules/router-dashboard/api/test_events.py test_events.py
    cp ${self}/modules/router-dashboard/api/test_charts.py test_charts.py
    cp ${self}/modules/router-dashboard/api/test_topology.py test_topology.py
    python3 test_topology.py -v
    cp ${self}/modules/router-dashboard/api/test_networkd_leases.py test_networkd_leases.py
    python3 test_health_clients.py -v
    python3 test_events.py -v
    python3 test_charts.py -v
    python3 test_networkd_leases.py -v
    touch $out
  '';

  router-dashboard-health-clients-eval = eval.mkNixosEvalCheck "router-dashboard-health-clients" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    {
      services.prometheus.enable = true;
      services.router-dashboard.clients.hiddenMacAddresses = [ "AA:BB:CC:DD:EE:01" ];
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = (envOf config).DASHBOARD_PROMETHEUS_URL == "http://127.0.0.1:9090";
          message = "router-dashboard should query the local Prometheus on loopback when it listens on 0.0.0.0.";
        }
        {
          assertion = lib.hasSuffix "/share/hwdata/oui.txt" (envOf config).DASHBOARD_OUI_FILE;
          message = "router-dashboard should read vendor names from the nixpkgs hwdata OUI list.";
        }
        {
          assertion = (envOf config).DASHBOARD_CLIENTS_STATE_FILE == "/var/lib/router-dashboard/clients-seen.json"
            && config.systemd.services.router-dashboard.serviceConfig.StateDirectory == "router-dashboard";
          message = "router-dashboard must own /var/lib/router-dashboard for the clients seen store.";
        }
        {
          assertion = builtins.fromJSON (envOf config).DASHBOARD_CLIENTS_HIDDEN_MACS == [ "AA:BB:CC:DD:EE:01" ];
          message = "clients.hiddenMacAddresses should reach the API server.";
        }
        {
          assertion = lib.hasInfix ''id="health-strip"'' dashboardIndex
            && lib.hasInfix ''data-dashboard-tab="clients"'' dashboardIndex
            && lib.hasInfix ''id="dashboard-grid-clients"'' dashboardIndex
            && lib.hasInfix "/js/widgets/health-strip.js" dashboardIndex
            && lib.hasInfix "/js/widgets/clients-widget.js" dashboardIndex;
          message = "index.html must carry the health strip, the Clients tab and their scripts.";
        }
        {
          assertion = lib.hasInfix "'overview', 'clients'," dashboardMain
            && lib.hasInfix "new ClientsWidget(" dashboardMain
            && lib.hasInfix "new HealthStrip(" dashboardMain;
          message = "main.js must register the Clients page and start the health strip.";
        }
      ];
    })
  ];

  router-dashboard-health-prometheus-prefix-eval = eval.mkNixosEvalCheck "router-dashboard-health-prometheus-prefix" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    {
      services.prometheus = {
        enable = true;
        listenAddress = "10.0.0.1";
        port = 9091;
        webExternalUrl = "https://router.example/prometheus/";
      };
    }
    ({ config, ... }: {
      assertions = [{
        assertion = (envOf config).DASHBOARD_PROMETHEUS_URL == "http://10.0.0.1:9091/prometheus";
        message = "router-dashboard should follow Prometheus' listen address and webExternalUrl path, got ${(envOf config).DASHBOARD_PROMETHEUS_URL}.";
      }];
    })
  ];

  router-dashboard-activity-eval = eval.mkNixosEvalCheck "router-dashboard-activity" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    ({ config, ... }: {
      assertions = [
        {
          assertion = (envOf config).DASHBOARD_HA_EVENTS == "0"
            && (envOf config).DASHBOARD_NETWORKD_DHCP == "0";
          message = "Without router-ha the activity feed should fall back to keepalived's own lines.";
        }
        {
          assertion = builtins.elem "systemd-journal" config.users.users.router-dashboard.extraGroups;
          message = "The activity feed reads the system journal.";
        }
        {
          assertion = lib.hasInfix "/js/widgets/activity-widget.js" dashboardIndex
            && lib.hasInfix "new ActivityWidget(" dashboardMain;
          message = "index.html and main.js must load and place the activity feed.";
        }
      ];
    })
  ];

  router-dashboard-charts-eval = eval.mkNixosEvalCheck "router-dashboard-charts" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    {
      services.prometheus = {
        enable = true;
        globalConfig.scrape_interval = "15s";
      };
      services.router-networking.wans.backup.device = "eth3";
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = builtins.fromJSON (envOf config).DASHBOARD_WAN_DEVICES == [ "eth0" "eth3" ];
          message = "The WAN throughput chart should cover every router-networking WAN, got ${(envOf config).DASHBOARD_WAN_DEVICES}.";
        }
        {
          assertion = (envOf config).DASHBOARD_PROMETHEUS_SCRAPE_INTERVAL == "15s";
          message = "Chart rate windows need Prometheus' scrape interval.";
        }
        {
          assertion = lib.hasInfix "/js/widgets/history-chart-widget.js" dashboardIndex
            && lib.hasInfix "new HistoryChartWidget(" dashboardMain;
          message = "index.html and main.js must load and place the history charts.";
        }
      ];
    })
  ];

  router-dashboard-topology-eval = eval.mkNixosEvalCheck "router-dashboard-topology" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    {
      services.router-dashboard.topology = {
        observer = "router";
        nodes = {
          router = { kind = "router"; };
          core = {
            kind = "switch";
            address = "10.0.10.2";
            uplink = { node = "router"; ownPort = { name = "gi1"; ifIndex = 1; }; };
          };
          desk = { kind = "switch"; managed = false; uplink.node = "core"; };
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion =
            let topology = builtins.fromJSON (envOf config).DASHBOARD_TOPOLOGY;
            in topology.observer == "router"
              && topology.nodes.core.uplink.ownPort.ifIndex == 1
              && !topology.nodes.desk.managed;
          message = "The declared topology should reach the API server.";
        }
        {
          assertion = lib.hasInfix "/js/widgets/topology-widget.js" dashboardIndex
            && lib.hasInfix "new TopologyWidget(" dashboardMain;
          message = "index.html and main.js must load and place the network map.";
        }
      ];
    })
  ];

  router-dashboard-topology-invalid-eval =
    let
      # Only this module's own failed messages, so nothing else can satisfy the check.
      failures = topology:
        let
          system = lib.nixosSystem {
            system = pkgs.stdenv.hostPlatform.system;
            modules = [
              self.nixosModules.router-networking
              self.nixosModules.router-dashboard
              baseRouter
              { services.router-dashboard = { inherit topology; }; }
            ];
          };
        in
        map (entry: entry.message) (builtins.filter
          (entry: !entry.assertion && lib.hasInfix "router-dashboard topology" entry.message)
          system.config.assertions);
      failsWith = text: topology:
        lib.assertMsg (lib.any (lib.hasInfix text) (failures topology))
          "Expected a topology assertion containing: ${text}";
    in
    assert failsWith "observer must name" { nodes.router = { }; };
    assert failsWith "must name declared" { observer = "a"; nodes.a.uplink.node = "missing"; };
    assert failsWith "must name declared" {
      observer = "a";
      nodes.a = { };
      extraLinks = [ { a = "a"; b = "missing"; } ];
    };
    assert failsWith "form a loop" {
      observer = "a";
      nodes = { a.uplink.node = "b"; b.uplink.node = "a"; };
    };
    assert lib.assertMsg (failures { } == [ ]) "An empty topology must be accepted.";
    pkgs.runCommand "router-dashboard-topology-invalid" { } "touch $out";

  # A role-wan dashboard interface (here a PPP device over eth0) replaces the
  # router-networking WANs, so the same bytes are not summed twice.
  router-dashboard-charts-explicit-wan-eval = eval.mkNixosEvalCheck "router-dashboard-charts-explicit-wan" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    {
      services.router-dashboard.interfaces = [
        { device = "ppp0"; label = "WAN"; role = "wan"; }
        { device = "eth1"; label = "LAN"; role = "lan"; }
      ];
    }
    ({ config, ... }: {
      assertions = [{
        assertion = builtins.fromJSON (envOf config).DASHBOARD_WAN_DEVICES == [ "ppp0" ];
        message = "Role-wan dashboard interfaces should replace the router-networking WANs, got ${(envOf config).DASHBOARD_WAN_DEVICES}.";
      }];
    })
  ];

  router-dashboard-networkd-dhcp-eval = eval.mkNixosEvalCheck "router-dashboard-networkd-dhcp" [
    self.nixosModules.router-networking
    self.nixosModules.router-dhcp
    self.nixosModules.router-dashboard
    baseRouter
    {
      services.router-networking.routedInterfaces.lan = {
        device = "eth1";
        ipv4Address = "10.0.10.1/24";
      };
      services.router-dhcp = {
        enable = true;
        interfaces.lan.enable = true;
      };
    }
    ({ config, ... }: {
      assertions = [{
        assertion = (envOf config).DASHBOARD_NETWORKD_DHCP == "1";
        message = "With router-dhcp the dashboard must read networkd's DHCP-server leases.";
      }];
    })
  ];

  router-dashboard-global-search-unit-tests = pkgs.runCommand "router-dashboard-global-search-unit-tests" {
    nativeBuildInputs = [ pkgs.nodejs ];
  } ''
    mkdir js api
    cp ${self}/modules/router-dashboard/js/global-search.js js/
    cp ${self}/modules/router-dashboard/api/test_global_search.js api/
    cd api
    node --test test_global_search.js
    touch $out
  '';

  router-dashboard-global-search-eval = eval.mkNixosEvalCheck "router-dashboard-global-search" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    {
      assertions = [
        {
          # global-search.js defines window.GlobalSearch, which main.js uses.
          assertion = lib.hasInfix ''<script src="/js/global-search.js"></script>
  <script src="/js/main.js"></script>'' dashboardIndex
            && lib.hasInfix "new GlobalSearch(" dashboardMain
            && !(lib.hasInfix "applySearch(" dashboardMain);
          message = "index.html must load global-search.js before main.js, and main.js must use it in place of the old widget-text search.";
        }
        {
          assertion = lib.hasInfix "focusSearchResult(target)" (builtins.readFile ../modules/router-dashboard/js/widgets/clients-widget.js)
            && lib.hasInfix "focusSearchResult(target)" (builtins.readFile ../modules/router-dashboard/js/widgets/inventory-widget.js);
          message = "Search results jump to a client row and an inventory entry through focusSearchResult().";
        }
      ];
    }
  ];

  router-dashboard-health-no-prometheus-eval = eval.mkNixosEvalCheck "router-dashboard-health-no-prometheus" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    ({ config, ... }: {
      assertions = [{
        assertion = config.services.router-dashboard.prometheusUrl == null
          && (envOf config).DASHBOARD_PROMETHEUS_URL == ""
          && (envOf config).DASHBOARD_PROMETHEUS_SCRAPE_INTERVAL == "1m";
        message = "router-dashboard must not point at a Prometheus the host does not run.";
      }];
    })
  ];
}
