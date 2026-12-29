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
      routedInterfaces = {
        lan = { device = "eth1"; ipv4Address = "10.0.10.1/24"; };
        iot = { device = "eth2"; ipv4Address = "10.0.20.1/24"; };
      };
    };
    services.router-dashboard.enable = true;
  };
in
{
  router-dashboard-top-talkers-unit-tests = pkgs.runCommand "router-dashboard-top-talkers-unit-tests" {
    nativeBuildInputs = [ pkgs.python3 ];
  } ''
    cp ${self}/modules/router-dashboard/api/server.py server.py
    cp ${self}/modules/router-dashboard/api/test_top_talkers.py test_top_talkers.py
    python3 test_top_talkers.py -v
    touch $out
  '';

  router-dashboard-top-talkers-eval = eval.mkNixosEvalCheck "router-dashboard-top-talkers" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    { services.router-dashboard.topTalkers.enable = true; }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.systemd.services ? router-dashboard-accounting
            && lib.elem "nftables.service" config.systemd.services.router-dashboard-accounting.partOf
            && lib.elem "nftables.service" config.systemd.services.router-dashboard-accounting.unitConfig.ReloadPropagatedFrom;
          message = "The accounting table must be reloaded with nftables, whose reload flushes the ruleset.";
        }
        {
          assertion = config.systemd.services.router-dashboard-accounting.serviceConfig ? ExecStop;
          message = "Stopping the accounting unit must delete its table, or the per-packet lookups outlive the option.";
        }
        {
          assertion = (envOf config).DASHBOARD_TOP_TALKERS == "1"
            && (envOf config).DASHBOARD_TOP_TALKERS_STATE_FILE == "/var/lib/router-dashboard/top-talkers.json";
          message = "topTalkers.enable should reach the API server with a state file in its state directory.";
        }
        {
          assertion = config.systemd.services.router-dashboard-accounting.environment.ACCOUNTING_INTERFACES == "eth2 eth1"
            || config.systemd.services.router-dashboard-accounting.environment.ACCOUNTING_INTERFACES == "eth1 eth2";
          message = "Hosts are counted on the routed LAN interfaces, never the WAN, got ${config.systemd.services.router-dashboard-accounting.environment.ACCOUNTING_INTERFACES}.";
        }
        {
          assertion = lib.hasInfix "/js/widgets/top-talkers-widget.js" dashboardIndex
            && lib.hasInfix "new TopTalkersWidget(" dashboardMain
            && lib.hasInfix "this.config.topTalkersEnabled" dashboardMain;
          message = "index.html and main.js must load the Top talkers card, behind the config flag.";
        }
      ];
    })
  ];

  router-dashboard-top-talkers-interfaces-eval = eval.mkNixosEvalCheck "router-dashboard-top-talkers-interfaces" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    {
      services.router-dashboard.topTalkers = {
        enable = true;
        interfaces = [ "br-lan" ];
      };
    }
    ({ config, ... }: {
      assertions = [{
        assertion = config.systemd.services.router-dashboard-accounting.environment.ACCOUNTING_INTERFACES == "br-lan";
        message = "topTalkers.interfaces should replace the derived LAN interfaces.";
      }];
    })
  ];

  router-dashboard-top-talkers-off-eval = eval.mkNixosEvalCheck "router-dashboard-top-talkers-off" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    ({ config, ... }: {
      assertions = [{
        assertion = !(config.systemd.services ? router-dashboard-accounting)
          && (envOf config).DASHBOARD_TOP_TALKERS == "0";
        message = "Accounting is opt-in: no nftables table or sampler unless topTalkers.enable is set.";
      }];
    })
  ];
}
