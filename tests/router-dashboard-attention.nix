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
  baseWidget = builtins.readFile ../modules/router-dashboard/js/widgets/base-widget.js;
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
  router-dashboard-attention-unit-tests = pkgs.runCommand "router-dashboard-attention-unit-tests" {
    nativeBuildInputs = [ pkgs.python3 pkgs.nodejs ];
  } ''
    mkdir js api
    cp ${self}/modules/router-dashboard/api/server.py api/
    cp ${self}/modules/router-dashboard/api/test_attention.py api/
    cp ${self}/modules/router-dashboard/api/test_attention.js api/
    cp ${self}/modules/router-dashboard/js/poll-health.js js/
    cp ${self}/modules/router-dashboard/js/attention-banners.js js/
    cd api
    python3 test_attention.py -v
    node --test test_attention.js
    touch $out
  '';

  router-dashboard-attention-eval = eval.mkNixosEvalCheck "router-dashboard-attention" [
    self.nixosModules.router-networking
    self.nixosModules.router-dashboard
    baseRouter
    {
      services.router-dashboard.attention.certificateFiles = [ "/var/lib/acme/router/cert.pem" ];
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = (envOf config).DASHBOARD_ATTENTION_DISK_PATHS == builtins.toJSON [ "/" "/var" "/nix" ]
            && (envOf config).DASHBOARD_ATTENTION_DISK_THRESHOLD == "90"
            && (envOf config).DASHBOARD_ATTENTION_CERT_DAYS == "14";
          message = "The disk banner watches /, /var and /nix at 90% by default (a full /var stops Kea writing leases).";
        }
        {
          assertion = (envOf config).DASHBOARD_ATTENTION_CERT_FILES == builtins.toJSON [ "/var/lib/acme/router/cert.pem" ]
            && lib.elem "-/var/lib/acme/router/cert.pem" config.systemd.services.router-dashboard.serviceConfig.ReadOnlyPaths
            && lib.elem pkgs.openssl config.systemd.services.router-dashboard.path;
          message = "Certificate files reach the API server, optional in ReadOnlyPaths so a missing one cannot stop the unit, with openssl on its PATH.";
        }
        {
          # INVARIANT: poll-health.js defines window.pollFetch before any
          # widget polls, so every poll is counted in the footer.
          assertion = lib.hasInfix ''<script src="/js/poll-health.js"></script>
  <script src="/js/widgets/base-widget.js"></script>'' dashboardIndex
            && lib.hasInfix ''<script src="/js/attention-banners.js"></script>'' dashboardIndex
            && lib.hasInfix ''id="attention-banners"'' dashboardIndex
            && lib.hasInfix ''id="poll-health"'' dashboardIndex
            && lib.hasInfix "window.pollFetch(`/api\${endpoint}`)" baseWidget
            && lib.hasInfix "new AttentionBanners(" dashboardMain
            && lib.hasInfix "new PollHealthFooter(window.pollHealth" dashboardMain;
          message = "index.html must load the banners and poll-health footer, and BaseWidget must poll through pollFetch.";
        }
      ];
    })
  ];
}
