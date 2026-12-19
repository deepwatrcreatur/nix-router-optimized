{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.services.router-observability;
  ulogdFlowFile =
    if cfg.ulogdOutputPlugin == "json" then "/var/log/ulogd/flow.json" else "/var/log/ulogd/flow.log";
in
{
  options.services.router-observability = {
    enable = mkEnableOption "flow logging and observability for the router";

    enableUlogd = mkOption {
      type = types.bool;
      default = true;
      description = "Enable ulogd2 for netfilter flow logging.";
    };

    enableVector = mkOption {
      type = types.bool;
      # WHY: Vector only parses ulogd's JSON output. Defaulting to true made
      # it look enabled (and dashboards expect it) while it never started.
      default = cfg.ulogdOutputPlugin == "json";
      defaultText = literalExpression ''config.services.router-observability.ulogdOutputPlugin == "json"'';
      description = ''
        Run Vector to parse ulogd's JSON flow log and forward it (to the
        journal, and to `exportLogs.upstreamVectorAddr` when set). Vector
        needs `ulogdOutputPlugin = "json"`; with `logemu` it does not start
        and evaluation warns.
      '';
    };

    ulogdGroup = mkOption {
      type = types.int;
      default = 1;
      description = "Netfilter NFLOG group for ulogd.";
    };

    ulogdOutputPlugin = mkOption {
      type = types.enum [ "logemu" "json" ];
      default = "logemu";
      description = ''
        Output plugin for ulogd netfilter flow logging.
        "logemu" (default) is shipped in standard pkgs.ulogd and outputs text logs to /var/log/ulogd/flow.log.
        "json" requires an overlay providing ulogd_output_JSON.so and outputs to /var/log/ulogd/flow.json.
      '';
    };

    ulogdLogRotate = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Rotate ulogd's flow log (`/var/log/ulogd/flow.log`, or `flow.json`
          with the JSON plugin). ulogd never rotates it itself, and on a busy
          router it can grow by gigabytes a day until `/` fills.
        '';
      };

      maxSize = mkOption {
        type = types.nullOr types.str;
        default = "500M";
        example = "1G";
        description = ''
          Rotate early once the flow log exceeds this size (logrotate
          `maxsize`, checked on every hourly logrotate run), even if a day
          has not passed. `null` rotates daily only.
        '';
      };

      rotate = mkOption {
        type = types.ints.positive;
        default = 7;
        description = ''
          Number of rotated flow logs to keep. With `maxSize`, a log is kept
          per rotation rather than per day, so disk use stays below roughly
          `(rotate + 1) * maxSize` plus one hour of growth.
        '';
      };
    };

    exportMetrics = {
      enable = mkEnableOption "remote writing metrics to an external store";
      remoteWriteUrl = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "http://victoria-metrics:8428/api/v1/write";
        description = "Prometheus remote write URL.";
      };
    };

    exportLogs = {
      enable = mkEnableOption "shipping flow logs to an external aggregator";
      upstreamVectorAddr = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "vector-central:6000";
        description = "Central Vector instance address.";
      };
    };
  };

  config = mkIf cfg.enable {
    warnings = optional (cfg.enableVector && cfg.ulogdOutputPlugin != "json") ''
      services.router-observability.enableVector is set, but Vector only
      reads ulogd's JSON output, so it will not start. Set
      services.router-observability.ulogdOutputPlugin = "json" (needs the
      flake's overlay for ulogd_output_JSON) or enableVector = false.
    '';

    services.ulogd = mkIf cfg.enableUlogd {
      enable = true;
      settings = {
        global = {
          logfile = "/var/log/ulogd/ulogd.log";
          plugin = [
            "${pkgs.ulogd}/lib/ulogd/ulogd_inppkt_NFLOG.so"
            "${pkgs.ulogd}/lib/ulogd/ulogd_raw2packet_BASE.so"
            "${pkgs.ulogd}/lib/ulogd/ulogd_filter_IFINDEX.so"
            "${pkgs.ulogd}/lib/ulogd/ulogd_filter_IP2STR.so"
            "${pkgs.ulogd}/lib/ulogd/ulogd_filter_PRINTPKT.so"
          ] ++ (
            if cfg.ulogdOutputPlugin == "json" then [
              "${pkgs.ulogd}/lib/ulogd/ulogd_output_JSON.so"
            ] else [
              "${pkgs.ulogd}/lib/ulogd/ulogd_output_LOGEMU.so"
            ]
          );
          stack =
            if cfg.ulogdOutputPlugin == "json" then
              "log1:NFLOG,base1:BASE,ifi1:IFINDEX,ip2str1:IP2STR,print1:PRINTPKT,json1:JSON"
            else
              "log1:NFLOG,base1:BASE,ifi1:IFINDEX,ip2str1:IP2STR,print1:PRINTPKT,emu1:LOGEMU";
        };
        log1 = {
          group = cfg.ulogdGroup;
        };
      }
      // (
        if cfg.ulogdOutputPlugin == "json" then {
          json1 = {
            file = ulogdFlowFile;
            sync = 1;
          };
        } else {
          emu1 = {
            file = ulogdFlowFile;
            sync = 1;
          };
        }
      );
    };

    # Ensure log directory exists
    systemd.services.ulogd.serviceConfig.LogsDirectory = "ulogd";

    # WHY: move-and-reopen instead of copytruncate (used for Suricata's EVE
    # log): ulogd reopens its LOGEMU/JSON output on SIGHUP (nixpkgs ExecReload),
    # so no lines are lost in a copy window, and Vector's file source follows
    # the rename by fingerprint. ulogd runs as root, so no `su` is needed.
    services.logrotate.settings.router-ulogd = mkIf (cfg.enableUlogd && cfg.ulogdLogRotate.enable) {
      files = [ ulogdFlowFile ];
      frequency = "daily";
      maxsize = cfg.ulogdLogRotate.maxSize;
      rotate = cfg.ulogdLogRotate.rotate;
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
      postrotate = "${config.systemd.package}/bin/systemctl try-reload-or-restart ulogd.service";
    };

    services.prometheus = mkIf cfg.exportMetrics.enable {
      remoteWrite = [
        {
          url = cfg.exportMetrics.remoteWriteUrl;
          queue_config = {
            max_shards = 10;
            min_shards = 1;
            max_samples_per_send = 500;
            capacity = 10000;
          };
        }
      ];
    };

    services.vector = mkIf (cfg.enableVector && cfg.ulogdOutputPlugin == "json") {
      enable = true;
      journaldAccess = true;
      settings = {
        sources.ulogd_json = {
          type = "file";
          include = [ "/var/log/ulogd/flow.json" ];
        };

        transforms.parse_ulogd = {
          type = "remap";
          inputs = [ "ulogd_json" ];
          source = ''
            . = parse_json!(.message)
            .timestamp = parse_timestamp!(.timestamp, "%Y-%m-%dT%H:%M:%S%.f%z")
          '';
        };

        sinks.console = {
          type = "console";
          inputs = [ "parse_ulogd" ];
          encoding.codec = "json";
        };

        sinks.upstream = mkIf cfg.exportLogs.enable {
          type = "vector";
          inputs = [ "parse_ulogd" ];
          address = cfg.exportLogs.upstreamVectorAddr;
          version = "2";
        };
      };
    };
  };
}
