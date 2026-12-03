{
  config,
  lib,
  options,
  ...
}:

with lib;

let
  cfg = config.services.router-pppoe;
  hasRouterOption = path: hasAttrByPath path options;
  hasRouterHa = hasRouterOption [ "services" "router-ha" "singleActiveUnits" ];
  routerHaEnabled = hasRouterHa && (config.services.router-ha.enable or false);
  pppdUnit = "pppd-${cfg.peerName}.service";
  listed =
    u:
    hasRouterHa
    && (
      elem u config.services.router-ha.singleActiveUnits
      || elem (removeSuffix ".service" u) config.services.router-ha.singleActiveUnits
    );
  manualHaUnit = listed pppdUnit;

  pppoeConfig = concatStringsSep "\n" (
    [
      # WHY: ppp >= 2.5.0 renamed rp-pppoe.so to pppoe.so.
      "plugin pppoe.so ${cfg.physicalDevice}"
      "ifname ${cfg.interfaceName}"
      "user \"${cfg.username}\""
      "hide-password"
      "noauth"
      "persist"
      "maxfail 0"
      "mtu ${toString cfg.mtu}"
      "mru ${toString cfg.mru}"
    ]
    ++ optionals cfg.defaultRoute [ "defaultroute" ]
    ++ optionals cfg.usePeerDns [ "usepeerdns" ]
    ++ optionals cfg.enableIpv6 [ "+ipv6" ]
    ++ optionals (cfg.serviceName != null) [ "rp_pppoe_service ${cfg.serviceName}" ]
    ++ optionals (cfg.accessConcentrator != null) [ "rp_pppoe_ac ${cfg.accessConcentrator}" ]
    ++ optionals (cfg.credentialsFile != null) [ "file ${cfg.credentialsFile}" ]
    ++ optionals (cfg.extraConfig != "") [ cfg.extraConfig ]
  );
in
{
  options.services.router-pppoe = {
    enable = mkEnableOption "PPPoE uplink wrapper for NixOS routers";

    peerName = mkOption {
      type = types.str;
      default = "wan";
      description = "Name of the underlying pppd peer.";
    };

    interfaceName = mkOption {
      type = types.str;
      default = "ppp0";
      description = "PPP interface name created by pppd.";
    };

    physicalDevice = mkOption {
      type = types.str;
      description = "Underlying ethernet interface used for PPPoE discovery.";
    };

    username = mkOption {
      type = types.str;
      description = "PPPoE username.";
    };

    credentialsFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Optional runtime path to additional pppd directives such as
        `password "secret"` or secret-file includes. This keeps secrets out of
        the Nix store.
      '';
    };

    serviceName = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Optional PPPoE service name.";
    };

    accessConcentrator = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Optional PPPoE access concentrator name.";
    };

    mtu = mkOption {
      type = types.int;
      default = 1492;
      description = "MTU for the PPPoE session.";
    };

    mru = mkOption {
      type = types.int;
      default = 1492;
      description = "MRU for the PPPoE session.";
    };

    defaultRoute = mkOption {
      type = types.bool;
      default = true;
      description = "Install the PPPoE session as the default route.";
    };

    usePeerDns = mkOption {
      type = types.bool;
      default = false;
      description = "Whether to accept DNS settings from the PPPoE peer.";
    };

    enableIpv6 = mkOption {
      type = types.bool;
      default = true;
      description = "Enable IPv6CP on the PPPoE session.";
    };

    extraConfig = mkOption {
      type = types.lines;
      default = "";
      description = "Additional raw pppd lines appended to the peer configuration.";
    };

    ha.singleActiveOwner = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Run the PPPoE session only on the VRRP MASTER. `pppd-<peerName>.service`
        does not start at boot; `services.router-ha` starts it on promotion to
        MASTER and stops it on BACKUP or FAULT so the BACKUP never opens a
        competing PPPoE session. Requires `services.router-ha.enable`.
      '';
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          # WHY: With VRRP HA, both nodes running pppd simultaneously opens a
          # second PPPoE session against the ISP (often dropping the active
          # session or failing auth). Ownership must be explicit.
          assertion = !routerHaEnabled || cfg.ha.singleActiveOwner || manualHaUnit;
          message = ''
            services.router-pppoe with services.router-ha needs explicit ownership. Set
              services.router-pppoe.ha.singleActiveOwner = true;
            so ${pppdUnit} runs only on the VRRP MASTER and the BACKUP never opens a competing PPPoE session.
          '';
        }
        {
          assertion = cfg.ha.singleActiveOwner -> routerHaEnabled;
          message = "services.router-pppoe.ha.singleActiveOwner requires services.router-ha.enable = true.";
        }
        {
          # WHY: router-ha.wan manages a physical link (down/up + MAC clone).
          # Pointing it at the virtual PPP interface breaks link bringup.
          assertion =
            !(
              routerHaEnabled
              && (config.services.router-ha.wan.enable or false)
              && config.services.router-ha.wan.interface == cfg.interfaceName
            );
          message = ''
            services.router-pppoe: services.router-ha.wan.interface must not be set to the PPP interface (${cfg.interfaceName}).
            Either set services.router-ha.wan.interface = "${cfg.physicalDevice}" or disable services.router-ha.wan when using services.router-pppoe.ha.singleActiveOwner = true.
          '';
        }
      ];

      warnings = optional (routerHaEnabled && !cfg.ha.singleActiveOwner && manualHaUnit) ''
        services.router-pppoe: ${pppdUnit} is listed in services.router-ha.singleActiveUnits
        by hand. Set services.router-pppoe.ha.singleActiveOwner = true instead; it also
        disables autostart so the BACKUP never dials at boot.
      '';

      services = {
        pppd = {
          enable = true;
          peers.${cfg.peerName} = {
            enable = true;
            autostart = !cfg.ha.singleActiveOwner;
            config = pppoeConfig;
          };
        };
      } // optionalAttrs (hasRouterOption [ "services" "router-networking" "wan" ]) {
        router-networking.wan = {
          device = mkDefault cfg.interfaceName;
          manageWithNetworkd = mkDefault false;
        };
      };
    }

    (mkIf cfg.ha.singleActiveOwner {
      # INVARIANT: only router-ha notify_master starts pppd-<peerName>.service.
      systemd.services."pppd-${cfg.peerName}" = {
        wantedBy = mkForce [ ];
      };
    })

    (optionalAttrs hasRouterHa {
      services.router-ha.singleActiveUnits = mkIf cfg.ha.singleActiveOwner [ pppdUnit ];
    })
  ]);
}
