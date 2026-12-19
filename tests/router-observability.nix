{
  self,
  lib,
  eval,
}:

# router-observability: Vector runs only when ulogd writes JSON, and saying
# otherwise warns instead of silently doing nothing.
let
  base = { services.router-observability.enable = true; };
in
{
  router-observability-vector-follows-plugin-eval = eval.mkNixosEvalCheck "router-observability-vector-follows-plugin" [
    self.nixosModules.router-observability
    base
    ({ config, ... }: {
      assertions = [
        {
          assertion = !config.services.router-observability.enableVector && !config.services.vector.enable;
          message = "With the default logemu output, enableVector must default to false and Vector must not run.";
        }
        {
          assertion = lib.all (w: !(lib.hasInfix "enableVector" w)) config.warnings;
          message = "The default configuration must not warn about Vector.";
        }
      ];
    })
  ];

  router-observability-vector-json-eval = eval.mkNixosEvalCheck "router-observability-vector-json" [
    self.nixosModules.router-observability
    base
    { services.router-observability.ulogdOutputPlugin = "json"; }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.services.router-observability.enableVector && config.services.vector.enable;
          message = "With ulogdOutputPlugin = json, Vector must be enabled by default.";
        }
      ];
    })
  ];

  router-observability-vector-logemu-warns-eval = eval.mkNixosEvalCheck "router-observability-vector-logemu-warns" [
    self.nixosModules.router-observability
    base
    { services.router-observability.enableVector = true; }
    ({ config, ... }: {
      assertions = [
        {
          assertion = !config.services.vector.enable;
          message = "Vector cannot run on logemu output.";
        }
        {
          assertion = lib.any (lib.hasInfix "enableVector is set, but Vector only") config.warnings;
          message = "Forcing enableVector with logemu output must warn.";
        }
      ];
    })
  ];

  # ulogd never rotates its flow log; on elitedesk flow.log reached 134 GiB.
  router-observability-ulogd-logrotate-eval = eval.mkNixosEvalCheck "router-observability-ulogd-logrotate" [
    self.nixosModules.router-observability
    base
    ({ config, ... }:
      let
        r = config.services.logrotate.settings.router-ulogd or null;
      in
      {
        assertions = [
          {
            assertion = r != null && r.files == [ "/var/log/ulogd/flow.log" ];
            message = "With logemu output, logrotate must rotate /var/log/ulogd/flow.log by default.";
          }
          {
            assertion = r.maxsize == "500M" && r.rotate == 7 && r.frequency == "daily" && r.compress;
            message = "ulogd logrotate defaults must be daily, maxsize 500M, rotate 7, compressed.";
          }
          {
            assertion = !(r.copytruncate or false) && lib.hasInfix "systemctl try-reload-or-restart ulogd.service" r.postrotate;
            message = "ulogd must be reloaded (SIGHUP reopen) after rotation instead of copytruncate.";
          }
          {
            assertion = config.services.logrotate.enable;
            message = "logrotate must be enabled when ulogd rotation is configured.";
          }
        ];
      })
  ];

  router-observability-ulogd-logrotate-json-eval = eval.mkNixosEvalCheck "router-observability-ulogd-logrotate-json" [
    self.nixosModules.router-observability
    base
    {
      services.router-observability = {
        ulogdOutputPlugin = "json";
        ulogdLogRotate = {
          maxSize = null;
          rotate = 3;
        };
      };
    }
    ({ config, ... }:
      let
        r = config.services.logrotate.settings.router-ulogd;
      in
      {
        assertions = [
          {
            assertion = r.files == [ "/var/log/ulogd/flow.json" ] && config.services.ulogd.settings.json1.file == "/var/log/ulogd/flow.json";
            message = "With json output, logrotate must rotate the file ulogd writes, /var/log/ulogd/flow.json.";
          }
          {
            assertion = r.maxsize == null && r.rotate == 3;
            message = "ulogdLogRotate.maxSize and rotate must pass through to logrotate.";
          }
        ];
      })
  ];

  router-observability-ulogd-logrotate-disabled-eval = eval.mkNixosEvalCheck "router-observability-ulogd-logrotate-disabled" [
    self.nixosModules.router-observability
    base
    { services.router-observability.ulogdLogRotate.enable = false; }
    ({ config, ... }: {
      assertions = [
        {
          assertion = !(config.services.logrotate.settings ? router-ulogd);
          message = "ulogdLogRotate.enable = false must not add a logrotate rule.";
        }
      ];
    })
  ];

  router-observability-ulogd-logrotate-no-ulogd-eval = eval.mkNixosEvalCheck "router-observability-ulogd-logrotate-no-ulogd" [
    self.nixosModules.router-observability
    base
    { services.router-observability.enableUlogd = false; }
    ({ config, ... }: {
      assertions = [
        {
          assertion = !(config.services.logrotate.settings ? router-ulogd);
          message = "Without ulogd there is no flow log to rotate.";
        }
      ];
    })
  ];
}
