{
  self,
  lib,
  eval,
  pkgs,
  ...
}:

let
  firewallBase = {
    services.router-firewall = {
      enable = true;
      wanInterfaces = [ "wan0" ];
      lanInterfaces = [ "lan0" ];
    };
  };

  routerNetworkingBase = {
    services.router-networking.routedInterfaces.lan = {
      device = "lan0";
      role = "lan";
      ipv4Address = "10.10.10.1/24";
    };
  };
  profileBase = {
    services.router-firewall = {
      enable = true;
      wanInterfaces = [ "wan0" ];
      lanInterfaces = [ "lan0" "iot0" ];
    };
    services.router-zones = {
      enable = true;
      zones = {
        wan.interfaces = [ "wan0" ];
        lan.interfaces = [ "lan0" ];
        iot.interfaces = [ "iot0" ];
      };
    };
  };
in
{
  router-network-security-suricata-eval = eval.mkNixosEvalCheck "router-network-security-suricata" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-network-security
    firewallBase
    routerNetworkingBase
    {
      services.router-network-security = {
        enable = true;
        suricata.enable = true;
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.services.suricata.enable;
          message = "router-network-security should enable upstream Suricata when requested.";
        }
        {
          assertion = (builtins.head config.services.suricata.settings.pcap).interface == "wan0";
          message = "router-network-security should derive Suricata capture interfaces from router-firewall.";
        }
        {
          assertion = config.services.suricata.settings.vars.address-groups.HOME_NET == "10.10.10.1/24";
          message = "router-network-security should derive HOME_NET from router-networking routed IPv4 CIDRs.";
        }
        {
          assertion = config.services.suricata.settings.vars.address-groups.EXTERNAL_NET == "any";
          message = "router-network-security should define a first-slice EXTERNAL_NET value the default Suricata ruleset can parse reliably.";
        }
        {
          assertion = config.systemd.services.suricata-update.wantedBy == [ ];
          message = "router-network-security should not make suricata-update an activation-time requirement by default.";
        }
        {
          assertion = config.systemd.timers.suricata-update.wantedBy == [ "timers.target" ];
          message = "router-network-security should keep Suricata rule updates timer-driven when activation updates are disabled.";
        }
        {
          assertion = config.systemd.timers.suricata-update.timerConfig.OnActiveSec == "15m";
          message = "router-network-security should delay the first timer-driven Suricata update long enough to keep activation offline-safe.";
        }
        {
          assertion = config.systemd.services ? router-suricata-seed-rules;
          message = "router-network-security should seed packaged Suricata rules before update/start.";
        }
        {
          assertion = lib.hasInfix "router-suricata-seed-rules"
            config.systemd.services.router-suricata-seed-rules.serviceConfig.ExecStart;
          message = "router-network-security should install a dedicated seed-rules helper script.";
        }
        {
          assertion = config.systemd.services.router-suricata-seed-rules.requiredBy == [
            "suricata.service"
            "suricata-update.service"
          ];
          message = "router-network-security should seed Suricata support files into the runtime rule path.";
        }
      ];
    })
  ];

  router-network-security-suricata-activation-update-eval = eval.mkNixosEvalCheck "router-network-security-suricata-activation-update" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-network-security
    firewallBase
    routerNetworkingBase
    {
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          startUpdateServiceOnActivation = true;
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.systemd.services.suricata-update.wantedBy == [ "multi-user.target" ];
          message = "router-network-security should preserve activation-time Suricata updates when explicitly requested.";
        }
        {
          assertion = config.systemd.timers.suricata-update.wantedBy == [ "timers.target" ];
          message = "router-network-security should keep the Suricata update timer enabled even when activation-time updates are requested.";
        }
      ];
    })
  ];

  router-network-security-suricata-custom-eve-eval = eval.mkNixosEvalCheck "router-network-security-suricata-custom-eve" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-network-security
    firewallBase
    routerNetworkingBase
    {
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          eveLog.file = "/var/log/router-ids/eve.json";
          extraSettings.run-as = {
            user = "ids";
            group = "ids";
          };
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.systemd.services.suricata.serviceConfig.ReadWritePaths == [
            "/var/log/suricata"
            "/var/log/router-ids"
          ];
          message = "router-network-security should make a custom EVE directory writable inside the Suricata sandbox.";
        }
        {
          assertion = builtins.elem "d /var/log/router-ids 0755 ids ids" config.systemd.tmpfiles.rules;
          message = "router-network-security should create a custom EVE directory owned by the Suricata run-as account.";
        }
        {
          assertion = config.services.logrotate.settings.router-suricata-eve.su == "ids ids";
          message = "router-network-security should rotate EVE logs as the Suricata run-as account.";
        }
        {
          assertion = config.services.router-network-security.suricata.evebox.inputFile == "/var/log/router-ids/eve.json";
          message = "router-network-security EveBox should follow a custom eveLog.file by default.";
        }
      ];
    })
  ];

  router-network-security-suricata-custom-outputs-eval = eval.mkNixosEvalCheck "router-network-security-suricata-custom-outputs" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-network-security
    firewallBase
    routerNetworkingBase
    {
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          extraSettings.outputs = [
            {
              fast = {
                enabled = true;
                filename = "fast.log";
              };
            }
          ];
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = (builtins.head config.services.suricata.settings.outputs) ? fast;
          message = "router-network-security should let extraSettings.outputs replace the generated eve-log output.";
        }
        {
          assertion = !(config.services.logrotate.settings ? router-suricata-eve);
          message = "router-network-security should not rotate a generated EVE path that custom outputs do not write.";
        }
      ];
    })
  ];

  router-network-security-suricata-evebox-eval = eval.mkNixosEvalCheck "router-network-security-suricata-evebox" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-network-security
    firewallBase
    routerNetworkingBase
    {
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          evebox.enable = true;
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.systemd.services ? router-evebox;
          message = "router-network-security should expose an EveBox service when requested.";
        }
        {
          assertion = lib.hasInfix "/bin/evebox --data-directory /var/lib/evebox server --config /nix/store/"
            config.systemd.services.router-evebox.serviceConfig.ExecStart;
          message = "router-network-security should pass EveBox a generated --config (database retention).";
        }
        {
          assertion = lib.hasInfix "-evebox.yaml --sqlite --no-tls --host 127.0.0.1 --port 5636 --input /var/log/suricata/eve.json --end --no-auth"
            config.systemd.services.router-evebox.serviceConfig.ExecStart;
          message = "router-network-security should launch EveBox against the local Suricata eve.json tail.";
        }
        {
          assertion = config.systemd.services.router-evebox.serviceConfig.ReadOnlyPaths == [ "/var/log/suricata" ];
          message = "router-network-security should allow EveBox to read the configured Suricata EVE directory so log rotation does not break access.";
        }
        {
          assertion =
            let
              eve = (builtins.head config.services.suricata.settings.outputs).eve-log;
            in
            eve.enabled && eve.filename == "/var/log/suricata/eve.json" && builtins.elem { alert.tagged-packets = "yes"; } eve.types;
          message = "router-network-security should configure an eve-log output at the file EveBox tails.";
        }
        {
          assertion = config.services.logrotate.settings.router-suricata-eve.files == [ "/var/log/suricata/eve.json" ];
          message = "router-network-security should rotate the EVE log.";
        }
      ];
    })
  ];

  # EveBox's SQLite store is unbounded without database.retention; on
  # elitedesk it reached 50 GiB. Builds the generated YAML and checks it.
  router-network-security-suricata-evebox-retention =
    let
      eveboxConfigOf =
        evebox:
        let
          config = eval.mkNixosConfig [
            self.nixosModules.router-firewall
            self.nixosModules.router-networking
            self.nixosModules.router-network-security
            firewallBase
            routerNetworkingBase
            {
              services.router-network-security = {
                enable = true;
                suricata = {
                  enable = true;
                  evebox = { enable = true; } // evebox;
                };
              };
            }
          ];
        in
        config.systemd.services.router-evebox.serviceConfig.ExecStart;
      defaults = eveboxConfigOf { };
      noSize = eveboxConfigOf {
        retentionDays = 3;
        retentionSize = null;
      };
    in
    pkgs.runCommand "router-network-security-suricata-evebox-retention" { } ''
      configOf() { printf '%s\n' "$1" | sed -n 's/.* --config \([^ ]*\) .*/\1/p'; }
      defaults=$(configOf ${lib.escapeShellArg defaults})
      noSize=$(configOf ${lib.escapeShellArg noSize})
      test -n "$defaults" && test -n "$noSize"

      cat "$defaults"
      grep -Eq '^database:$' "$defaults"
      grep -Eq '^ +retention:$' "$defaults"
      grep -Eq '^ +days: 7$' "$defaults"
      grep -Eq '^ +size: "?10GB"?$' "$defaults"

      cat "$noSize"
      grep -Eq '^ +days: 3$' "$noSize"
      if grep -q 'size' "$noSize"; then
        echo "retentionSize = null must omit database.retention.size" >&2
        exit 1
      fi

      touch "$out"
    '';

  /* router-network-security-suricata-evebox-package-assets = pkgs.runCommand
    "router-network-security-suricata-evebox-package-assets"
    {
      eveboxPkg = pkgs.callPackage ../pkgs/evebox-with-webapp.nix { };
      nativeBuildInputs = [ pkgs.binutils ];
    }
    ''
      strings "$eveboxPkg/bin/evebox" | grep -F "webapp/index.html" >/dev/null
      touch "$out"
    ''; */

  router-network-security-snort-eval = eval.mkNixosEvalCheck "router-network-security-snort" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-network-security
    firewallBase
    routerNetworkingBase
    {
      services.router-network-security = {
        enable = true;
        snort = {
          enable = true;
          profile = "security";
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.systemd.services ? router-snort;
          message = "router-network-security should expose a Snort systemd service when requested.";
        }
        {
          assertion = lib.hasInfix "/bin/snort -c " config.systemd.services.router-snort.serviceConfig.ExecStart;
          message = "router-network-security should launch the packaged Snort binary.";
        }
        {
          assertion = lib.hasInfix "--daq-mode passive -i wan0 -i lan0" config.systemd.services.router-snort.serviceConfig.ExecStart;
          message = "router-network-security should pass derived interfaces into Snort.";
        }
        {
          assertion = lib.hasInfix "--lua 'HOME_NET = '\\''10.10.10.1/24'\\'''"
            config.systemd.services.router-snort.serviceConfig.ExecStart;
          message = "router-network-security should inject the derived HOME_NET into Snort.";
        }
      ];
    })
  ];

  router-network-security-zeek-eval = eval.mkNixosEvalCheck "router-network-security-zeek" [
    self.nixosModules.router-firewall
    self.nixosModules.router-network-security
    firewallBase
    {
      services.router-network-security = {
        enable = true;
        zeek.enable = true;
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.systemd.services ? router-zeek-wan0;
          message = "router-network-security should create a Zeek service for each capture interface.";
        }
        {
          assertion = lib.hasInfix "/bin/zeek -i wan0" config.systemd.services.router-zeek-wan0.serviceConfig.ExecStart;
          message = "router-network-security should launch Zeek with the interface-specific command line.";
        }
        {
          assertion = lib.hasInfix "local" config.systemd.services.router-zeek-lan0.serviceConfig.ExecStart;
          message = "router-network-security should load the default local Zeek policy script.";
        }
      ];
    })
  ];

  router-network-security-no-engine-fails-eval = eval.mkNixosEvalFailureCheck "router-network-security-no-engine-fails" [
    self.nixosModules.router-firewall
    self.nixosModules.router-network-security
    firewallBase
    {
      services.router-network-security.enable = true;
    }
  ];

  router-network-security-suricata-evebox-without-suricata-fails-eval = eval.mkNixosEvalFailureCheck "router-network-security-suricata-evebox-without-suricata" [
    self.nixosModules.router-firewall
    self.nixosModules.router-network-security
    firewallBase
    {
      services.router-network-security = {
        enable = true;
        suricata.evebox.enable = true;
      };
    }
  ];

  # router-h99: inspection profiles on router-zones zone pairs.
  router-network-security-profiles-eval = eval.mkNixosEvalCheck "router-network-security-profiles" [
    self.nixosModules.router-firewall
    self.nixosModules.router-zones
    self.nixosModules.router-network-security
    profileBase
    {
      services.router-firewall = {
        autoInterfacesFromOptimizations = false;
        enableIpv4Masquerade = false;
        wanInterfaces = lib.mkForce [ ];
        lanInterfaces = lib.mkForce [ ];
      };
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          captureBackend = "af-packet";
          profiles.iot-egress = {
            fromZone = "iot";
            toZone = "wan";
            rules = [ ''alert tcp any any -> any any (msg:"iot beacon"; content:"BEACON"; sid:9000001; rev:1;)'' ];
          };
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = map (a: a.interface) config.services.suricata.settings.af-packet == [ "iot0" "wan0" ];
          message = "profiles should limit Suricata capture to the interfaces of the profile zones.";
        }
        {
          assertion = config.services.router-firewall.flowtable.excludeInterfaces == [ "iot0" "wan0" ];
          message = "profile interfaces must be excluded from the router-firewall flowtable.";
        }
        {
          assertion = lib.hasInfix "content:\"BEACON\"" config.environment.etc."suricata/router-profiles.rules".text;
          message = "profile rules must be written to the local rules file.";
        }
        {
          assertion = builtins.elem config.environment.etc."suricata/router-profiles.rules".source
            config.systemd.services.suricata.restartTriggers;
          message = "Suricata must restart when the generated profile rules source changes.";
        }
        {
          assertion = builtins.elem "/etc/suricata/router-profiles.rules" config.services.suricata.settings."rule-files";
          message = "Suricata must load the profile rules file.";
        }
        {
          assertion = builtins.elem "suricata.rules" config.services.suricata.settings."rule-files";
          message = "the packaged/updated rule set must stay loaded next to the profile rules.";
        }
      ];
    })
  ];

  router-network-security-profiles-flowtable-script-eval = eval.mkNixosEvalCheck "router-network-security-profiles-flowtable-script" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-zones
    self.nixosModules.router-network-security
    profileBase
    {
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          profiles.iot-egress = { fromZone = "iot"; toZone = "wan"; };
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          # lan0 is outside every profile, so it stays the only offloaded device.
          assertion = lib.hasInfix "configured_ifaces=(lan0)" config.systemd.services.router-firewall-flowtable.script;
          message = "the flowtable must keep only interfaces outside the inspected zones.";
        }
      ];
    })
  ];

  router-network-security-profiles-without-zones-fails-eval = eval.mkNixosAssertionFailureCheck "router-network-security-profiles-without-zones" "needs services.router-zones" [
    self.nixosModules.router-firewall
    self.nixosModules.router-network-security
    firewallBase
    {
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          profiles.p = { fromZone = "iot"; toZone = "wan"; };
        };
      };
    }
  ];

  router-network-security-profiles-unknown-zone-fails-eval = eval.mkNixosAssertionFailureCheck "router-network-security-profiles-unknown-zone" "that router-zones does not define" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-zones
    self.nixosModules.router-network-security
    profileBase
    {
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          profiles.p = { fromZone = "iot"; toZone = "nowhere"; };
        };
      };
    }
  ];

  router-network-security-profiles-drop-rule-fails-eval = eval.mkNixosAssertionFailureCheck "router-network-security-profiles-drop-rule" "accepts only single-line `alert` rules" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-zones
    self.nixosModules.router-network-security
    profileBase
    {
      services.router-network-security = {
        enable = true;
        suricata = {
          enable = true;
          profiles.p = {
            fromZone = "iot";
            toZone = "wan";
            rules = [ ''drop tcp any any -> any any (msg:"inline block"; sid:9000002; rev:1;)'' ];
          };
        };
      };
    }
  ];

  router-network-security-profiles-uncaptured-interface-fails-eval = eval.mkNixosAssertionFailureCheck "router-network-security-profiles-uncaptured-interface" "that `interfaces` does not capture" [
    self.nixosModules.router-firewall
    self.nixosModules.router-networking
    self.nixosModules.router-zones
    self.nixosModules.router-network-security
    profileBase
    {
      services.router-network-security = {
        enable = true;
        interfaces = [ "wan0" ];
        suricata = {
          enable = true;
          profiles.p = { fromZone = "iot"; toZone = "wan"; };
        };
      };
    }
  ];
}
