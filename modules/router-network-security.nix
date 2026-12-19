{
  config,
  lib,
  options,
  pkgs,
  ...
}:

with lib;

let
  # WHY: shellcheck generated scripts at build time (modules/lib/shell.nix).
  inherit (import ./lib/shell.nix { inherit pkgs lib; }) writeCheckedShellScript;
  cfg = config.services.router-network-security;
  hasRouterOption = path: hasAttrByPath path options;

  optimizationInterfaces =
    if hasRouterOption [ "services" "router-optimizations" "interfaces" ] then
      config.services.router-optimizations.interfaces or { }
    else
      { };

  firewallCfg =
    if hasRouterOption [ "services" "router-firewall" ] then
      config.services.router-firewall
    else
      { };

  zonesCfg =
    if hasRouterOption [ "services" "router-zones" "zones" ] then config.services.router-zones else { };

  routedInterfaces =
    if hasRouterOption [ "services" "router-networking" "routedInterfaces" ] then
      config.services.router-networking.routedInterfaces or { }
    else
      { };

  sanitizeName = name: builtins.replaceStrings [ "." ":" "@" "/" "-" ] [ "_" "_" "_" "_" "_" ] name;

  optimizationCaptureInterfaces = mapAttrsToList (_name: iface: iface.device) optimizationInterfaces;

  firewallCaptureInterfaces =
    (firewallCfg.wanInterfaces or [ ])
    ++ (firewallCfg.lanInterfaces or [ ])
    ++ (firewallCfg.managementInterfaces or [ ])
    ++ (firewallCfg.extraTrustedInterfaces or [ ])
    ++ (firewallCfg.overlayInterfaces or [ ])
    ++ optional ((firewallCfg.tailscaleInterface or null) != null) firewallCfg.tailscaleInterface;

  derivedInterfaces = unique (filter (iface: iface != null && iface != "") (optimizationCaptureInterfaces ++ firewallCaptureInterfaces));
  effectiveInterfaces = if cfg.interfaces != [ ] then cfg.interfaces else derivedInterfaces;

  # Inspection profiles (router-h99): a profile names a zone pair whose
  # traffic Suricata inspects, alert-only.
  profileList = mapAttrsToList (name: profile: profile // { inherit name; }) cfg.suricata.profiles;
  zoneInterfaces = zone: (zonesCfg.zones or { }).${zone}.interfaces or [ ];
  profileInterfaces = unique (
    concatMap (profile: zoneInterfaces profile.fromZone ++ zoneInterfaces profile.toZone) profileList
  );
  # WHY: with profiles and no explicit `interfaces`, Suricata watches only the
  # profile zones; Snort and Zeek keep their own interface selection.
  suricataInterfaces =
    if cfg.interfaces == [ ] && profileInterfaces != [ ] then profileInterfaces else effectiveInterfaces;
  profileRulesPath = "/etc/suricata/router-profiles.rules";
  profileRulesText =
    concatStringsSep "\n" (
      concatMap (
        profile: [ "# profile ${profile.name}: ${profile.fromZone} -> ${profile.toZone}" ] ++ profile.rules
      ) profileList
    )
    + "\n";
  isAlertRule = rule: builtins.match "[[:space:]]*alert[[:space:]][^\n]*" rule != null;

  # WHY: the firewall module is optional. An mkIf alone still makes Nix
  # check the option path when the firewall module has not been imported.
  flowtableExclusions = optionalAttrs (
    hasRouterOption [ "services" "router-firewall" "flowtable" "excludeInterfaces" ]
  ) {
    # INVARIANT: the flowtable fast path can only start on its ingress devices.
    services.router-firewall.flowtable.excludeInterfaces = mkIf (profileInterfaces != [ ]) profileInterfaces;
  };

  derivedHomeNetworks = mapAttrsToList (_name: iface: iface.ipv4Address) routedInterfaces;
  effectiveHomeNetworks =
    if cfg.homeNetworks != [ ] then
      cfg.homeNetworks
    else if derivedHomeNetworks != [ ] then
      derivedHomeNetworks
    else
      [ "any" ];
  eveboxPackage = pkgs.callPackage ../pkgs/evebox-with-webapp.nix { };
  eveboxInputDir = dirOf cfg.suricata.evebox.inputFile;
  # WHY: EveBox's SQLite store has no size cap unless configured; at a busy
  # site 7 days of events reached 50 GiB and filled `/`. Retention is only
  # settable through the YAML config, not server flags.
  eveboxConfig = (pkgs.formats.yaml { }).generate "evebox.yaml" {
    database.retention =
      { days = cfg.suricata.evebox.retentionDays; }
      // optionalAttrs (cfg.suricata.evebox.retentionSize != null) {
        size = cfg.suricata.evebox.retentionSize;
      };
  };
  suricataSettings = config.services.suricata.settings;
  suricataLogDir = suricataSettings."default-log-dir";
  eveLogDir = dirOf cfg.suricata.eveLog.file;
  # The generated eve-log output is only used when the consumer has not
  # supplied their own outputs.
  eveLogActive = cfg.suricata.enable && cfg.suricata.eveLog.enable && !(cfg.suricata.extraSettings ? outputs);
  eveLogOutsideLogDir = eveLogActive && eveLogDir != suricataLogDir;

  snortHomeNet =
    if effectiveHomeNetworks == [ ] || effectiveHomeNetworks == [ "any" ] then
      "any"
    else if builtins.length effectiveHomeNetworks == 1 then
      builtins.head effectiveHomeNetworks
    else
      "[${concatStringsSep "," effectiveHomeNetworks}]";
  suricataHomeNet =
    if effectiveHomeNetworks == [ ] || effectiveHomeNetworks == [ "any" ] then
      "any"
    else if builtins.length effectiveHomeNetworks == 1 then
      builtins.head effectiveHomeNetworks
    else
      "[${concatStringsSep "," effectiveHomeNetworks}]";

  snortInterfaceArgs = concatMapStrings (iface: " -i ${escapeShellArg iface}") effectiveInterfaces;
  snortLuaArgs =
    concatMapStrings
      (chunk: " --lua ${escapeShellArg chunk}")
      (
        [
          "HOME_NET = '${snortHomeNet}'"
          "EXTERNAL_NET = 'any'"
        ]
        ++ cfg.snort.extraLuaChunks
      );

  zeekServices = listToAttrs (
    map
      (
        iface:
        let
          sanitized = sanitizeName iface;
          logDir = "/var/log/zeek/${sanitized}";
          statusDir = "/run/router-network-security/zeek";
          statusFile = "${statusDir}/${sanitized}.status";
        in
        nameValuePair "router-zeek-${sanitized}" {
          description = "Router Zeek sensor (${iface})";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          wantedBy = [ "multi-user.target" ];
          path = [ cfg.zeek.package pkgs.coreutils ];
          serviceConfig = {
            Type = "simple";
            Restart = "on-failure";
            User = "zeek";
            Group = "zeek";
            RuntimeDirectory = "router-network-security/zeek";
            StateDirectory = "zeek";
            LogsDirectory = "zeek/${sanitized}";
            WorkingDirectory = logDir;
            ExecStart = concatStringsSep " " (
              [
                "${cfg.zeek.package}/bin/zeek"
                "-i"
                (escapeShellArg iface)
                "-U"
                (escapeShellArg statusFile)
              ]
              ++ (map escapeShellArg cfg.zeek.extraArgs)
              ++ (map escapeShellArg cfg.zeek.scripts)
            );
            NoNewPrivileges = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            ProtectKernelTunables = true;
            ProtectControlGroups = true;
            ProtectKernelLogs = true;
            ProtectHostname = true;
            ReadWritePaths = [ logDir statusDir ];
          };
        }
      )
      effectiveInterfaces
  );

  suricataRulePath = "/var/lib/suricata/rules";
  packagedSuricataShare = "${cfg.suricata.package}/share/suricata";
  suricataSeedScript = writeCheckedShellScript "router-suricata-seed-rules" ''
    set -euo pipefail

    install -d -m 0755 -o ${config.services.suricata.settings.run-as.user} -g ${config.services.suricata.settings.run-as.group} /var/lib/suricata
    install -d -m 0755 -o ${config.services.suricata.settings.run-as.user} -g ${config.services.suricata.settings.run-as.group} ${suricataRulePath}

    for support_file in classification.config reference.config; do
      if [ ! -e "${suricataRulePath}/$support_file" ]; then
        install -m 0644 -o ${config.services.suricata.settings.run-as.user} -g ${config.services.suricata.settings.run-as.group} \
          "${packagedSuricataShare}/$support_file" "${suricataRulePath}/$support_file"
      fi
    done

    for rule_file in "${packagedSuricataShare}"/rules/*.rules; do
      target="${suricataRulePath}/$(basename "$rule_file")"
      if [ ! -e "$target" ]; then
        install -m 0644 -o ${config.services.suricata.settings.run-as.user} -g ${config.services.suricata.settings.run-as.group} \
          "$rule_file" "$target"
      fi
    done

    fallback_rules="${suricataRulePath}/.suricata.rules.fallback"

    : > "$fallback_rules"
    chown ${config.services.suricata.settings.run-as.user}:${config.services.suricata.settings.run-as.group} "$fallback_rules"
    chmod 0644 "$fallback_rules"

    for rule_file in "${packagedSuricataShare}"/rules/*.rules; do
        case "$(basename "$rule_file")" in
          dnp3-events.rules|modbus-events.rules)
            continue
            ;;
        esac
      cat "$rule_file" >> "$fallback_rules"
      printf '\n' >> "$fallback_rules"
    done

    if [ ! -e "${suricataRulePath}/suricata.rules" ] || grep -Eq 'sid:(227000[0-6]|225000[1-3]|225000[5-9]);' "${suricataRulePath}/suricata.rules"; then
      mv "$fallback_rules" "${suricataRulePath}/suricata.rules"
    else
      rm -f "$fallback_rules"
    fi
  '';
in
{
  options.services.router-network-security = {
    enable = mkEnableOption "router-oriented packet security sensors";

    interfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        Interfaces to inspect. When empty, derived from router-firewall and
        router-optimizations interface data.
      '';
    };

    homeNetworks = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        Networks considered local/protected for IDS/NSM configuration. When
        empty, derived from router-networking routed interface IPv4 CIDRs.
      '';
    };

    suricata = {
      enable = mkEnableOption "Suricata network IDS";

      package = mkPackageOption pkgs "suricata" { };

      captureBackend = mkOption {
        type = types.enum [
          "pcap"
          "af-packet"
        ];
        default = "pcap";
        description = "Capture backend used for the generated Suricata interface configuration.";
      };

      enabledSources = mkOption {
        type = types.listOf types.str;
        default = [
          "abuse.ch/sslbl-blacklist"
          "abuse.ch/sslbl-c2"
          "abuse.ch/sslbl-ja3"
          "et/open"
          "etnetera/aggressive"
          "stamus/lateral"
          "oisf/trafficid"
          "tgreen/hunting"
          "pawpatrules"
          "ptrules/open"
        ];
        description = "Rule sources enabled through the upstream Suricata module.";
      };

      disabledRules = mkOption {
        type = types.listOf types.str;
        default = [
          "2270000"
          "2270001"
          "2270002"
          "2270003"
          "2270004"
          "2270005"
          "2270006"
          "2250001"
          "2250002"
          "2250003"
          "2250005"
          "2250006"
          "2250007"
          "2250008"
          "2250009"
        ];
        description = "Rule IDs disabled through the upstream Suricata module.";
      };

      eveLog = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Write Suricata events as EVE JSON. Without an `outputs` section
            Suricata inspects traffic but records nothing, so this is on by
            default. When `extraSettings.outputs` is set it replaces this
            output, and the rotation and directory handling here are skipped.
          '';
        };

        file = mkOption {
          type = types.str;
          default = "/var/log/suricata/eve.json";
          description = "Absolute path of the EVE JSON log. EveBox tails this file by default.";
        };

        types = mkOption {
          type = types.listOf types.str;
          default = [ "alert" "anomaly" "http" "dns" "tls" "ssh" "flow" ];
          description = "EVE event types to log.";
        };

        retentionDays = mkOption {
          type = types.ints.positive;
          default = 7;
          description = "Number of daily rotated EVE log files to keep.";
        };
      };

      profiles = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              fromZone = mkOption {
                type = types.str;
                description = "Source `services.router-zones` zone of the inspected pair.";
              };

              toZone = mkOption {
                type = types.str;
                description = "Destination `services.router-zones` zone of the inspected pair.";
              };

              rules = mkOption {
                type = types.listOf types.str;
                default = [ ];
                example = [
                  ''alert tcp any any -> any any (msg:"iot to wan beacon"; content:"BEACON"; sid:9000001; rev:1;)''
                ];
                description = ''
                  Local Suricata rules loaded for this profile, one `alert` rule
                  per entry. Only `alert` rules are accepted: profiles are
                  alert-only. Suricata has a single detection engine, so a rule
                  applies to every interface of every profile; scope it with
                  addresses, or use the `in_iface` field of the EVE alert.
                '';
              };
            };
          }
        );
        default = { };
        example = literalExpression ''
          {
            iot-egress = {
              fromZone = "iot";
              toZone = "wan";
            };
          }
        '';
        description = ''
          Named, alert-only inspection profiles on `services.router-zones` zone
          pairs. Suricata then captures only the interfaces of the zones named
          here (unless `interfaces` is set), and those interfaces are removed
          from the router-firewall flowtable so offload cannot hide long-lived
          flows from inspection. Inline blocking (NFQUEUE/IPS) is not
          supported. See docs/router-network-security.md#inspection-profiles.
        '';
      };

      extraSettings = mkOption {
        type = types.attrs;
        default = { };
        description = "Additional Suricata settings merged into the generated upstream settings tree.";
      };

      evebox = {
        enable = mkEnableOption "a local EveBox UI for Suricata EVE events";

        package = mkOption {
          type = types.package;
          default = eveboxPackage;
          defaultText = literalExpression "pkgs.callPackage ../pkgs/evebox-with-webapp.nix { }";
          description = ''
            EveBox package to run. The default rebuilds the nixpkgs EveBox
            package with the upstream `webapp/` assets copied into the embedded
            `resources/` tree so the UI works for flake consumers.
          '';
        };

        host = mkOption {
          type = types.str;
          default = "127.0.0.1";
          description = "Address EveBox binds to.";
        };

        port = mkOption {
          type = types.port;
          default = 5636;
          description = "TCP port EveBox binds to.";
        };

        inputFile = mkOption {
          type = types.str;
          default = cfg.suricata.eveLog.file;
          defaultText = literalExpression "config.services.router-network-security.suricata.eveLog.file";
          description = "Suricata EVE JSON file EveBox tails.";
        };

        noAuth = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Disable EveBox's built-in authentication. This first slice assumes
            EveBox stays bound to localhost and is exposed only through a
            consumer-managed trusted reverse proxy path.
          '';
        };

        retentionDays = mkOption {
          type = types.ints.positive;
          default = 7;
          description = "Days of events EveBox keeps in its SQLite database (`database.retention.days`).";
        };

        retentionSize = mkOption {
          type = types.nullOr types.str;
          default = "10GB";
          example = "20GB";
          description = ''
            Maximum size of EveBox's SQLite database (`database.retention.size`,
            for example `"10GB"` or `"500MB"`). EveBox deletes the oldest events
            once it is exceeded, even if they are younger than `retentionDays`.
            `null` disables size-based retention, leaving the database
            unbounded within `retentionDays`.
          '';
        };

        extraArgs = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Additional arguments appended to the EveBox server command.";
        };
      };

      startUpdateServiceOnActivation = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether `suricata-update.service` should be started directly as part of
          normal activation. When false, the update service remains available for
          manual runs and its timer stays enabled, but activation is not blocked by
          transient WAN or DNS failures.
        '';
      };

      seedPackagedRules = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Seed the runtime Suricata rule directory with the packaged baseline
          support files and built-in event rules before update or sensor start.
          This keeps `suricata -T` viable even when remote rule updates have not
          run yet.
        '';
      };
    };

    snort = {
      enable = mkEnableOption "Snort 3 network IDS/IPS sensor";

      package = mkPackageOption pkgs "snort" { };

      profile = mkOption {
        type = types.enum [
          "balanced"
          "connectivity"
          "max_detect"
          "security"
          "inline"
        ];
        default = "security";
        description = "Base Snort configuration profile from the packaged defaults.";
      };

      daqMode = mkOption {
        type = types.enum [
          "passive"
          "inline"
          "read-file"
        ];
        default = "passive";
        description = "DAQ mode passed to Snort.";
      };

      alertMode = mkOption {
        type = types.str;
        default = "alert_fast";
        description = "Snort alert mode passed via `-A`.";
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Additional arguments appended to the Snort command line.";
      };

      extraLuaChunks = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Extra `--lua` chunks appended after the generated HOME_NET/EXTERNAL_NET overrides.";
      };
    };

    zeek = {
      enable = mkEnableOption "Zeek network security monitor";

      package = mkPackageOption pkgs "zeek" { };

      scripts = mkOption {
        type = types.listOf types.str;
        default = [ "local" ];
        description = "Zeek scripts loaded after the interface and status-file arguments.";
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Additional Zeek arguments prepended before the script list.";
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [ flowtableExclusions {
    assertions = [
      {
        assertion = cfg.suricata.enable || cfg.snort.enable || cfg.zeek.enable;
        message = "router-network-security: enable at least one of suricata, snort, or zeek.";
      }
      {
        assertion = !cfg.suricata.evebox.enable || cfg.suricata.enable;
        message = "router-network-security: services.router-network-security.suricata.evebox requires Suricata to be enabled.";
      }
      {
        assertion =
          (!cfg.suricata.enable || suricataInterfaces != [ ])
          && (!(cfg.snort.enable || cfg.zeek.enable) || effectiveInterfaces != [ ]);
        message = "router-network-security: set interfaces explicitly or provide capture interfaces through Suricata profile zones or router-firewall/router-optimizations interface data.";
      }
      {
        assertion = cfg.suricata.profiles == { } || cfg.suricata.enable;
        message = "router-network-security: suricata.profiles requires suricata.enable.";
      }
      {
        assertion = cfg.suricata.profiles == { } || (config.services.router-zones.enable or false);
        message = "router-network-security: suricata.profiles needs services.router-zones (import and enable it).";
      }
    ]
    ++ concatMap (profile: [
      {
        assertion =
          cfg.suricata.profiles == { }
          || (hasAttr profile.fromZone (zonesCfg.zones or { }) && hasAttr profile.toZone (zonesCfg.zones or { }));
        message = "router-network-security: profile '${profile.name}' names a zone (${profile.fromZone} -> ${profile.toZone}) that router-zones does not define.";
      }
      {
        assertion = all (iface: elem iface suricataInterfaces) (
          zoneInterfaces profile.fromZone ++ zoneInterfaces profile.toZone
        );
        message = "router-network-security: profile '${profile.name}' zones have interfaces that `interfaces` does not capture; add them or leave `interfaces` empty.";
      }
      {
        assertion = all isAlertRule profile.rules;
        message = "router-network-security: profile '${profile.name}' accepts only single-line `alert` rules (alert-only; no drop, reject or pass).";
      }
    ]) profileList;


    warnings = optionals (cfg.suricata.enable && cfg.snort.enable) [
      "router-network-security: Suricata and Snort are both enabled. Concurrent full-packet engines on the same interfaces can be expensive and may require consumer-side tuning."
    ];

    services.suricata = mkIf cfg.suricata.enable {
      enable = true;
      package = cfg.suricata.package;
      inherit (cfg.suricata) enabledSources disabledRules;
      settings =
        {
          vars.address-groups.HOME_NET = suricataHomeNet;
          vars.address-groups.EXTERNAL_NET = "any";
        }
        // optionalAttrs (cfg.suricata.captureBackend == "pcap") {
          pcap = map (iface: { interface = iface; }) suricataInterfaces;
        }
        // optionalAttrs (cfg.suricata.captureBackend == "af-packet") {
          # GOTCHA: the kernel keeps one AF_PACKET fanout group per cluster-id
          # and binds it to one device, so interfaces sharing an id are not
          # all captured. Give each interface its own id (the first stays 99).
          af-packet = imap0 (
            index: iface:
            {
              interface = iface;
              cluster-id = toString (99 + index);
              cluster-type = "cluster_flow";
              defrag = "yes";
            }
          ) suricataInterfaces;
        }
        // optionalAttrs (cfg.suricata.profiles != { }) {
          "rule-files" = [
            "suricata.rules"
            profileRulesPath
          ];
        }
        # UPSTREAM: nixpkgs services.suricata defaults settings.outputs to null,
        # which makes Suricata inspect traffic but record nothing.
        # See docs/router-network-security.md#event-output-eve-json
        // optionalAttrs eveLogActive {
          outputs = [
            {
              eve-log = {
                enabled = true;
                filetype = "regular";
                filename = cfg.suricata.eveLog.file;
                community-id = true;
                types = map (
                  type: if type == "alert" then { alert.tagged-packets = "yes"; } else type
                ) cfg.suricata.eveLog.types;
              };
            }
          ];
        }
        // cfg.suricata.extraSettings;
    };

    # WHY: Suricata never rotates its own logs; without this eve.json (which
    # includes flow and DNS events) grows until the disk fills. copytruncate
    # keeps Suricata's open file handle valid, and EveBox follows truncation.
    services.logrotate.settings.router-suricata-eve = mkIf eveLogActive {
      files = [ cfg.suricata.eveLog.file ];
      frequency = "daily";
      rotate = cfg.suricata.eveLog.retentionDays;
      compress = true;
      delaycompress = true;
      copytruncate = true;
      missingok = true;
      notifempty = true;
      # The log directory is owned by Suricata's run-as account.
      su = "${suricataSettings.run-as.user} ${suricataSettings.run-as.group}";
    };

    environment.etc."suricata/router-profiles.rules" = mkIf (cfg.suricata.enable && cfg.suricata.profiles != { }) {
      text = profileRulesText;
    };

    users.groups.snort = mkIf cfg.snort.enable { };
    users.users.snort = mkIf cfg.snort.enable {
      isSystemUser = true;
      group = "snort";
    };

    users.groups.zeek = mkIf cfg.zeek.enable { };
    users.users.zeek = mkIf cfg.zeek.enable {
      isSystemUser = true;
      group = "zeek";
    };

    users.groups.evebox = mkIf cfg.suricata.evebox.enable { };
    users.users.evebox = mkIf cfg.suricata.evebox.enable {
      isSystemUser = true;
      group = "evebox";
      extraGroups = [ "suricata" ];
    };

    # UPSTREAM: nixpkgs only makes default-log-dir writable (ProtectSystem=strict);
    # an EVE file elsewhere needs its directory created and allowed too.
    systemd.tmpfiles.rules = mkIf eveLogOutsideLogDir [
      "d ${eveLogDir} 0755 ${suricataSettings.run-as.user} ${suricataSettings.run-as.group}"
    ];

    systemd.services = mkMerge [
      (mkIf (cfg.suricata.enable && cfg.suricata.profiles != { }) {
        # WHY: rule-files refers to a stable /etc path, so the YAML alone
        # cannot trigger a restart when only the local signatures change.
        suricata.restartTriggers = [ config.environment.etc."suricata/router-profiles.rules".source ];
      })
      (mkIf eveLogOutsideLogDir {
        suricata.serviceConfig.ReadWritePaths = mkForce [
          suricataLogDir
          eveLogDir
        ];
      })
      (mkIf (cfg.suricata.enable && cfg.suricata.seedPackagedRules) {
        router-suricata-seed-rules = {
          description = "Seed baseline Suricata rules for offline-safe startup";
          requiredBy = [
            "suricata.service"
            "suricata-update.service"
          ];
          before = [
            "suricata.service"
            "suricata-update.service"
          ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = suricataSeedScript;
          };
        };
      })
      (mkIf (cfg.suricata.enable && !cfg.suricata.startUpdateServiceOnActivation) {
        suricata-update.wantedBy = mkForce [ ];
      })
      (mkIf cfg.suricata.evebox.enable {
        router-evebox = {
          description = "Router EveBox server";
          after = [ "network-online.target" "suricata.service" ];
          wants = [ "network-online.target" ];
          wantedBy = [ "multi-user.target" ];
          path = [ cfg.suricata.evebox.package ];
          serviceConfig = {
            Type = "simple";
            Restart = "on-failure";
            User = "evebox";
            Group = "evebox";
            StateDirectory = "evebox";
            WorkingDirectory = "/var/lib/evebox";
            ExecStart = concatStringsSep " " (
              [
                "${cfg.suricata.evebox.package}/bin/evebox"
                "--data-directory"
                "/var/lib/evebox"
                "server"
                "--config"
                "${eveboxConfig}"
                "--sqlite"
                "--no-tls"
                "--host"
                (escapeShellArg cfg.suricata.evebox.host)
                "--port"
                (toString cfg.suricata.evebox.port)
                "--input"
                (escapeShellArg cfg.suricata.evebox.inputFile)
                "--end"
              ]
              ++ optionals cfg.suricata.evebox.noAuth [ "--no-auth" ]
              ++ map escapeShellArg cfg.suricata.evebox.extraArgs
            );
            NoNewPrivileges = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            ProtectKernelTunables = true;
            ProtectControlGroups = true;
            ProtectKernelLogs = true;
            ProtectHostname = true;
            ReadOnlyPaths = [ eveboxInputDir ];
            ReadWritePaths = [ "/var/lib/evebox" ];
          };
        };
      })
      (mkIf cfg.snort.enable {
        router-snort = {
          description = "Router Snort sensor";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          wantedBy = [ "multi-user.target" ];
          path = [ cfg.snort.package ];
          serviceConfig = {
            Type = "simple";
            Restart = "on-failure";
            User = "snort";
            Group = "snort";
            LogsDirectory = "router-snort";
            RuntimeDirectory = "router-snort";
            StateDirectory = "router-snort";
            ExecStartPre = "!${cfg.snort.package}/bin/snort -T -c ${cfg.snort.package}/etc/snort/${cfg.snort.profile}.lua --daq-dir ${cfg.snort.package}/lib/snort/daq --daq-mode ${cfg.snort.daqMode}${snortInterfaceArgs} -A ${cfg.snort.alertMode} -l /var/log/router-snort${snortLuaArgs}";
            ExecStart = "!${cfg.snort.package}/bin/snort -c ${cfg.snort.package}/etc/snort/${cfg.snort.profile}.lua --daq-dir ${cfg.snort.package}/lib/snort/daq --daq-mode ${cfg.snort.daqMode}${snortInterfaceArgs} -A ${cfg.snort.alertMode} -l /var/log/router-snort${snortLuaArgs}${optionalString (cfg.snort.extraArgs != [ ]) " ${escapeShellArgs cfg.snort.extraArgs}"}";
            NoNewPrivileges = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            ProtectKernelTunables = true;
            ProtectControlGroups = true;
            ProtectKernelLogs = true;
            ProtectHostname = true;
            ReadOnlyPaths = [ "${cfg.snort.package}/etc/snort" ];
            ReadWritePaths = [ "/var/log/router-snort" ];
          };
        };
      })
      (mkIf cfg.zeek.enable zeekServices)
    ];

    systemd.timers = mkIf cfg.suricata.enable {
      suricata-update = {
        wantedBy = [ "timers.target" ];
        timerConfig = mkIf (!cfg.suricata.startUpdateServiceOnActivation) {
          OnBootSec = mkForce null;
          OnActiveSec = mkDefault "15m";
        };
      };
    };
  } ]);
}
