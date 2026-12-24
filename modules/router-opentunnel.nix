{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.router-opentunnel;
  dnsLabel = "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
  client = lib.getExe cfg.package;
  routes = lib.filterAttrs (_: route: route.enable) cfg.routes;
  profile = (pkgs.formats.toml { }).generate "opentunnel.toml" {
    routes = lib.mapAttrs (_: route: "127.0.0.1:${toString route.port}") routes;
  };
in
{
  imports = [ ./router-tunnels.nix ];
  options.services.router-opentunnel = {
    enable = lib.mkEnableOption "public HTTPS routes through OpenTunnel";
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../pkgs/opentunnel.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ../pkgs/opentunnel.nix { }";
      description = "OpenTunnel client with foreground serve support.";
    };
    hostname = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "${dnsLabel}\\.opentunnel\\.xyz");
      default = null;
      description = "Assigned profile hostname for dashboard links only. Leave null to omit links.";
    };
    routes = lib.mkOption {
      default = { };
      description = "Public DNS labels mapped to local HTTP listeners. Names are public configuration.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            enable = lib.mkEnableOption "publishing this route";
            port = lib.mkOption {
              type = lib.types.port;
              description = "Loopback TCP port of an independently authenticated application.";
            };
          };
        }
      );
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = routes != { };
        message = "router-opentunnel requires an explicitly enabled route.";
      }
      {
        assertion = lib.all (name: builtins.match dnsLabel name != null) (builtins.attrNames routes);
        message = "OpenTunnel routes must be lowercase DNS labels.";
      }
    ];
    services.router-tunnels = {
      enable = lib.mkDefault true;
      tunnels = lib.mapAttrsToList (name: route: {
        inherit name;
        provider = "opentunnel";
        systemdUnit = "router-opentunnel.service";
        publicUrl = if cfg.hostname == null then null else "https://${name}.${cfg.hostname}";
        description = "OpenTunnel to loopback port ${toString route.port}";
      }) routes;
    };
    systemd.services.router-opentunnel = {
      description = "OpenTunnel HTTPS client";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        HOME = "/var/lib/router-opentunnel";
        XDG_CONFIG_HOME = "/run/router-opentunnel/config";
        XDG_RUNTIME_DIR = "/run/router-opentunnel";
        XDG_DATA_HOME = "/var/lib/router-opentunnel/data";
        XDG_STATE_HOME = "/var/lib/router-opentunnel/state";
      };
      serviceConfig = {
        DynamicUser = true;
        StateDirectory = "router-opentunnel";
        RuntimeDirectory = "router-opentunnel";
        StateDirectoryMode = "0700";
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        Restart = "on-failure";
        RestartSec = 15;
        TimeoutStartSec = "10min";
        # WHY: the CLI tightens profile permissions. Give it a private writable copy.
        ExecStartPre = "${pkgs.coreutils}/bin/install -Dm600 ${profile} /run/router-opentunnel/config/opentunnel/default.toml";
        ExecStart = "${client} serve";
      };
      # UPSTREAM: serve alone waits indefinitely on a fresh profile. Once its
      # socket exists, up enrolls or reloads that process without user systemd.
      postStart = ''
        export PATH=${pkgs.coreutils}/bin
        for _ in {1..100}; do
          if test -S "$XDG_RUNTIME_DIR/opentunnel/default.sock"; then
            exec ${client} up
          fi
          sleep 0.1
        done
        exit 1
      '';
    };
  };
}
