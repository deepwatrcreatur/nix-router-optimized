{
  config,
  lib,
  pkgs,
  ...
}:

with lib;

let
  cfg = config.services.router-firewall;
  optimizationInterfaces = config.services.router-optimizations.interfaces or { };
  routedIfaces = config.services.router-networking.routedInterfaces or { };

  cnt = optionalString cfg.useCounters "counter ";

  interfaceByRole =
    role:
    mapAttrsToList (_name: iface: iface.device) (
      filterAttrs (_name: iface: iface.role == role) optimizationInterfaces
    );

  wanInterfaces = if cfg.wanInterfaces != [ ] then cfg.wanInterfaces else interfaceByRole "wan";

  lanInterfaces = if cfg.lanInterfaces != [ ] then cfg.lanInterfaces else interfaceByRole "lan";

  managementInterfaces =
    if cfg.managementInterfaces != [ ] then cfg.managementInterfaces else interfaceByRole "management";

  trustedInterfaces = unique (cfg.extraTrustedInterfaces ++ lanInterfaces ++ managementInterfaces);
  allRouterInterfaces = unique (wanInterfaces ++ trustedInterfaces);
  allOverlayInterfaces = unique (
    cfg.overlayInterfaces ++ optional (cfg.tailscaleInterface != null) cfg.tailscaleInterface
  );
  effectiveHairpinCidrs =
    if cfg.hairpinNat.ipv4Cidrs != [ ] then
      cfg.hairpinNat.ipv4Cidrs
    else
      mapAttrsToList (_name: iface: iface.ipv4Address) routedIfaces;

  quotedSet = ifaces: concatStringsSep ", " (map (iface: "\"${iface}\"") ifaces);
  maybeSet = ifaces: if ifaces == [ ] then "" else "{${quotedSet ifaces}}";
  tcpPortSet = ports: concatStringsSep ", " (map toString ports);
  cidrSet = cidrs: concatStringsSep ", " cidrs;
  flowtableRuleCommentPrefix = "router-firewall-flowtable";
  flowtablePortRangeType = types.strMatching "^[0-9]+-[0-9]+$";
  flowtablePortExprType = types.oneOf [
    types.port
    flowtablePortRangeType
  ];
  normalizePortExpr = port: toString port;
  portExprSet = ports: concatStringsSep ", " (map normalizePortExpr ports);
  excludeRuleText = protocol: ports: "${protocol} dport != { ${portExprSet ports} }";
  parsePortRange =
    range:
    let
      match = builtins.match "^([0-9]+)-([0-9]+)$" range;
    in
    if match == null then
      null
    else
      {
        start = builtins.fromJSON (builtins.elemAt match 0);
        end = builtins.fromJSON (builtins.elemAt match 1);
      };
  validPortRange =
    range:
    let
      parsed = parsePortRange range;
    in
    parsed != null && parsed.start <= parsed.end;
  flowtableExcludedUdpPorts = unique (
    (map normalizePortExpr cfg.flowtable.excludeUdpPorts)
    ++ optional cfg.flowtable.sipFriendly.enable "5060"
    ++ optional cfg.flowtable.sipFriendly.enable "5061"
    ++ optional cfg.flowtable.sipFriendly.enable "10000-20000"
  );
  flowtableExcludedTcpPorts = unique (
    (map normalizePortExpr cfg.flowtable.excludeTcpPorts)
    ++ optional cfg.flowtable.sipFriendly.enable "5060"
    ++ optional cfg.flowtable.sipFriendly.enable "5061"
  );
  flowtableInsertRules =
    let
      tcpRule =
        if flowtableExcludedTcpPorts == [ ] then
          ''meta l4proto tcp flow add @f comment "${flowtableRuleCommentPrefix} tcp"''
        else
          ''${excludeRuleText "tcp" flowtableExcludedTcpPorts} flow add @f comment "${flowtableRuleCommentPrefix} tcp"'';
      udpRule =
        if flowtableExcludedUdpPorts == [ ] then
          ''meta l4proto udp flow add @f comment "${flowtableRuleCommentPrefix} udp"''
        else
          ''${excludeRuleText "udp" flowtableExcludedUdpPorts} flow add @f comment "${flowtableRuleCommentPrefix} udp"'';
    in
    [
      tcpRule
      udpRule
    ];

  mkInputRule =
    ifaces: rule:
    optionalString (ifaces != [ ]) ''
      iifname ${maybeSet ifaces} ${rule}
    '';

  mkForwardRule =
    srcIfaces: dstIfaces: suffix:
    optionalString (srcIfaces != [ ] && dstIfaces != [ ]) ''
      iifname ${maybeSet srcIfaces} oifname ${maybeSet dstIfaces} ${suffix}
    '';
in
{
  options.services.router-firewall = {
    enable = mkEnableOption "role-aware nftables policy for routed NixOS routers";

    autoInterfacesFromOptimizations = mkOption {
      type = types.bool;
      default = true;
      description = "Derive WAN/LAN/management interfaces from services.router-optimizations.interfaces when explicit lists are not set.";
    };

    wanInterfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Explicit WAN interfaces. Leave empty to derive from router-optimizations.";
    };

    lanInterfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Explicit LAN interfaces. Leave empty to derive from router-optimizations.";
    };

    managementInterfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Explicit management interfaces. Leave empty to derive from router-optimizations.";
    };

    extraTrustedInterfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Additional trusted router-facing interfaces.";
    };

    overlayInterfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "tailscale0"
        "nb-router"
        "ztXXXXXXXX"
      ];
      description = ''
        Mesh VPN overlay interfaces (Tailscale, Netbird, ZeroTier, etc.) that
        receive router-aware input and forwarding rules.

        Each interface listed here gets:
        - unrestricted input to the router
        - forwarding from the overlay to all router interfaces
        - forwarding from trusted interfaces back to the overlay

        Use the per-module options (services.router-tailscale,
        services.router-netbird, …) to populate this list automatically.
      '';
    };

    tailscaleInterface = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Deprecated: use overlayInterfaces instead.

        When set, appended to overlayInterfaces automatically so existing
        configurations continue to work without changes.
      '';
    };

    allowSsh = mkOption {
      type = types.bool;
      default = true;
      description = "Allow SSH from trusted interfaces.";
    };

    dnsInterfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Interfaces allowed to reach router DNS/DHCP services. Defaults to trusted interfaces.";
    };

    dnsTcpPorts = mkOption {
      type = types.listOf types.int;
      default = [ 53 ];
      description = "TCP DNS-like ports exposed on dnsInterfaces.";
    };

    dnsUdpPorts = mkOption {
      type = types.listOf types.int;
      default = [
        53
        67
        68
        547
      ];
      description = "UDP DNS/DHCP-like ports exposed on dnsInterfaces.";
    };

    lanToWan = mkOption {
      type = types.bool;
      default = true;
      description = "Allow LAN interfaces to forward to WAN.";
    };

    managementToWan = mkOption {
      type = types.bool;
      default = true;
      description = "Allow management interfaces to forward to WAN.";
    };

    allowTrustedInterconnect = mkOption {
      type = types.bool;
      default = true;
      description = "Allow forwarding between trusted interfaces such as LAN and management.";
    };

    enableIpv6 = mkOption {
      type = types.bool;
      default = true;
      description = "Enable IPv6 ICMP and DHCPv6 allowances.";
    };

    wanUdpPorts = mkOption {
      type = types.listOf types.int;
      default = [ ];
      description = "UDP ports exposed on WAN, for example WireGuard or Tailscale.";
    };

    wanTcpPorts = mkOption {
      type = types.listOf types.int;
      default = [ ];
      description = "TCP ports exposed on WAN, for example 80/443.";
    };

    trustedTcpPorts = mkOption {
      type = types.listOf types.int;
      default = [ ];
      description = "TCP ports exposed on trusted interfaces.";
    };

    trustedUdpPorts = mkOption {
      type = types.listOf types.int;
      default = [ ];
      description = "UDP ports exposed on trusted interfaces.";
    };

    inputLogPrefix = mkOption {
      type = types.str;
      default = "FW-INPUT-DROP ";
      description = "Prefix for logged input drops.";
    };

    forwardLogPrefix = mkOption {
      type = types.str;
      default = "FW-FORWARD-DROP ";
      description = "Prefix for logged forward drops.";
    };

    invalidLogPrefix = mkOption {
      type = types.str;
      default = "FW-INVALID ";
      description = "Prefix for logged invalid forwarded packets.";
    };

    extraInputRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables input-chain rules appended before final drop.";
    };

    extraInputEarlyRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables input-chain rules prepended at the very beginning.";
    };

    extraWanLocalRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables rules for traffic FROM WAN TO the router.";
    };

    extraLanLocalRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables rules for traffic FROM LAN TO the router.";
    };

    extraMgmtLocalRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables rules for traffic FROM management TO the router.";
    };

    extraForwardRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables forward-chain rules appended before final drop.";
    };

    extraForwardEarlyRules = mkOption {
      type = types.lines;
      default = "";
      description = ''
        Extra nftables forward-chain rules inserted after base conntrack safety
        handling and before built-in interface dispatch.
      '';
    };

    extraOutputRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables output-chain rules appended before the final accept.";
    };

    extraOutputEarlyRules = mkOption {
      type = types.lines;
      default = "";
      description = ''
        Extra nftables output-chain rules inserted at the very beginning.
      '';
    };

    extraFilterTableRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables declarations inserted at table inet filter scope, such as sets and helper chains.";
    };

    extraWanInRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables rules for traffic FROM WAN THROUGH the router.";
    };

    extraLanInRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables rules for traffic FROM LAN THROUGH the router.";
    };

    extraMgmtInRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables rules for traffic FROM management THROUGH the router.";
    };

    enableIpv4Masquerade = mkOption {
      type = types.bool;
      default = true;
      description = "Masquerade IPv4 traffic exiting WAN interfaces.";
    };

    enableNat64Masquerade = mkOption {
      type = types.bool;
      default = true;
      description = "Masquerade Tayga NAT64 pool traffic exiting WAN interfaces.";
    };

    extraIpv6NatRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables rules for the ip6 nat postrouting chain.";
    };

    extraIpv6PreroutingRules = mkOption {
      type = types.lines;
      default = "";
      description = "Extra nftables rules for the ip6 nat prerouting chain.";
    };

    hairpinNat.enable = mkEnableOption "IPv4 hairpin NAT for trusted segments";

    hairpinNat.ipv4Cidrs = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        IPv4 CIDRs eligible for trusted-to-trusted hairpin masquerading. When
        left empty, routed interface IPv4 CIDRs from router-networking are used.
      '';
    };

    tcpMssClamp.enable = mkEnableOption "TCP MSS clamping on forwarded WAN traffic";

    tcpMssClamp.value = mkOption {
      type = types.oneOf [
        types.str
        types.int
      ];
      default = "rt mtu";
      description = ''
        MSS clamp value. Use `"rt mtu"` for path-MTU-aware clamping, or an
        explicit MSS integer such as `1452`.
      '';
    };

    flowtable.enable = mkEnableOption "nftables flowtable acceleration" // {
      default = true;
    };

    flowtable.interfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Interfaces used by the nftables flowtable. Defaults to all router interfaces.";
    };

    flowtable.excludeInterfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "br-iot" ];
      description = ''
        Interfaces removed from the flowtable after `flowtable.interfaces` (or
        the all-router-interfaces default) is resolved. The flowtable fast path
        starts at an ingress hook attached only to the flowtable's devices, so
        traffic that arrives on an excluded interface always takes the normal
        forward path, where packet inspection sees all of it. conntrack may
        still mark such a flow `[OFFLOAD]`, because `flow add` sets the flag.
        `services.router-network-security.suricata.profiles` fills this in for
        the zones it inspects.
      '';
    };

    flowtable.excludeUdpPorts = mkOption {
      type = types.listOf flowtablePortExprType;
      default = [ ];
      example = [
        5060
        5061
        "10000-20000"
      ];
      description = ''
        UDP destination ports or ranges excluded from flowtable acceleration.
        Use this for protocols that stay more stable on normal conntrack/NAT
        handling than on aggressive forwarding offload, such as SIP/RTP.
      '';
    };

    flowtable.excludeTcpPorts = mkOption {
      type = types.listOf flowtablePortExprType;
      default = [ ];
      example = [
        5060
        5061
      ];
      description = ''
        TCP destination ports or ranges excluded from flowtable acceleration.
        This is usually most relevant for SIP deployments that use TCP/TLS
        signaling.
      '';
    };

    flowtable.sipFriendly.enable = mkEnableOption "safe SIP/RTP flowtable exclusions" // {
      description = ''
        Exclude common SIP signaling and RTP media ports from flowtable
        acceleration while keeping flow offload enabled for most other traffic.
        This is a practical homelab default when phones or ATAs register fine
        but calls become flaky or lose audio under aggressive forwarding
        offload.
      '';
    };

    loggingRateLimit = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Rate-limit drop logging to prevent log flooding under port scans or attacks.";
      };

      rate = mkOption {
        type = types.str;
        default = "5/second";
        example = "10/minute";
        description = "nftables rate expression for log lines (e.g., \"5/second\", \"10/minute\").";
      };

      burst = mkOption {
        type = types.int;
        default = 10;
        description = "Burst allowance above the rate limit before logs are suppressed.";
      };
    };

    flowLogging = {
      enable = mkEnableOption "high-performance flow logging via NFLOG (ulogd)";
      group = mkOption {
        type = types.int;
        default = 1;
        description = "NFLOG group ID for flow logging.";
      };
    };

    useCounters = mkOption {
      type = types.bool;
      default = false;
      description = "Add 'counter' to firewall rules for traffic statistics in the dashboard.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.autoInterfacesFromOptimizations || wanInterfaces != [ ];
        message = "router-firewall needs at least one WAN interface, either explicit or derived from router-optimizations.";
      }
      {
        assertion = !(config.services.nftables-fasttrack.enable or false);
        message = "router-firewall and nftables-fasttrack cannot both be enabled. Disable nftables-fasttrack when using router-firewall.";
      }
      {
        assertion = all validPortRange (filter builtins.isString cfg.flowtable.excludeUdpPorts);
        message = "router-firewall flowtable.excludeUdpPorts range strings must be valid port ranges with start <= end.";
      }
      {
        assertion = all validPortRange (filter builtins.isString cfg.flowtable.excludeTcpPorts);
        message = "router-firewall flowtable.excludeTcpPorts range strings must be valid port ranges with start <= end.";
      }
    ];

    networking.nftables.enable = true;
    networking.firewall.enable = false;

    networking.nftables.ruleset = ''
      table inet mangle {
        chain forward {
          type filter hook forward priority mangle; policy accept;

          ${optionalString (cfg.tcpMssClamp.enable && trustedInterfaces != [ ] && wanInterfaces != [ ]) ''
            iifname ${maybeSet trustedInterfaces} oifname ${maybeSet wanInterfaces} tcp flags syn tcp option maxseg size set ${toString cfg.tcpMssClamp.value}
            iifname ${maybeSet wanInterfaces} oifname ${maybeSet trustedInterfaces} tcp flags syn tcp option maxseg size set ${toString cfg.tcpMssClamp.value}
          ''}
        }
      }

      table inet filter {
        ${cfg.extraFilterTableRules}

        ${optionalString cfg.flowLogging.enable ''
          chain flow-logger {
            log group ${toString cfg.flowLogging.group}
          }
        ''}

        chain WAN_LOCAL {
          ${optionalString cfg.enableIpv6 ''
            udp dport 546 accept comment "DHCPv6 client"
          ''}
          ${optionalString (cfg.wanTcpPorts != [ ]) ''
            tcp dport {${tcpPortSet cfg.wanTcpPorts}} accept
          ''}
          ${optionalString (cfg.wanUdpPorts != [ ]) ''
            udp dport {${tcpPortSet cfg.wanUdpPorts}} accept
          ''}
          ${cfg.extraWanLocalRules}
        }

        chain LAN_LOCAL {
          ${optionalString cfg.allowSsh ''
            tcp dport 22 accept
          ''}
          ${
            let
              dnsIfaces = if cfg.dnsInterfaces != [ ] then cfg.dnsInterfaces else trustedInterfaces;
              isLan = optimizationInterfaces == { } || elem "lan" (
                mapAttrsToList (_name: iface: iface.role) (
                  filterAttrs (n: v: elem v.device lanInterfaces) optimizationInterfaces
                )
              );
            in
            optionalString isLan (
              optionalString (cfg.dnsUdpPorts != [ ]) ''
                udp dport {${tcpPortSet cfg.dnsUdpPorts}} accept
              ''
              + optionalString (elem 67 cfg.dnsUdpPorts && elem 68 cfg.dnsUdpPorts) ''
                udp sport {67, 68} accept
              ''
              + optionalString (cfg.dnsTcpPorts != [ ]) ''
                tcp dport {${tcpPortSet cfg.dnsTcpPorts}} accept
              ''
            )
          }
          ${optionalString (cfg.trustedTcpPorts != [ ]) ''
            tcp dport {${tcpPortSet cfg.trustedTcpPorts}} accept
          ''}
          ${optionalString (cfg.trustedUdpPorts != [ ]) ''
            udp dport {${tcpPortSet cfg.trustedUdpPorts}} accept
          ''}
          ${cfg.extraLanLocalRules}
        }

        chain MGMT_LOCAL {
          ${optionalString cfg.allowSsh ''
            tcp dport 22 accept
          ''}
          ${
            let
              dnsIfaces = if cfg.dnsInterfaces != [ ] then cfg.dnsInterfaces else trustedInterfaces;
              isMgmt = optimizationInterfaces == { } || elem "management" (
                mapAttrsToList (_name: iface: iface.role) (
                  filterAttrs (n: v: elem v.device managementInterfaces) optimizationInterfaces
                )
              );
            in
            optionalString isMgmt (
              optionalString (cfg.dnsUdpPorts != [ ]) ''
                udp dport {${tcpPortSet cfg.dnsUdpPorts}} accept
              ''
              + optionalString (elem 67 cfg.dnsUdpPorts && elem 68 cfg.dnsUdpPorts) ''
                udp sport {67, 68} accept
              ''
              + optionalString (cfg.dnsTcpPorts != [ ]) ''
                tcp dport {${tcpPortSet cfg.dnsTcpPorts}} accept
              ''
            )
          }
          ${optionalString (cfg.trustedTcpPorts != [ ]) ''
            tcp dport {${tcpPortSet cfg.trustedTcpPorts}} accept
          ''}
          ${optionalString (cfg.trustedUdpPorts != [ ]) ''
            udp dport {${tcpPortSet cfg.trustedUdpPorts}} accept
          ''}
          ${cfg.extraMgmtLocalRules}
        }

        chain WAN_IN {
          ${cfg.extraWanInRules}
          # Default drop via forward chain policy
        }

        chain LAN_IN {
          ${optionalString cfg.lanToWan (mkForwardRule lanInterfaces wanInterfaces "accept")}
          ${
            if cfg.allowTrustedInterconnect && lanInterfaces != [ ] then
              ''
                iifname ${maybeSet lanInterfaces} oifname ${maybeSet trustedInterfaces} accept
              ''
            else
              ""
          }
          ${cfg.extraLanInRules}
        }

        chain MGMT_IN {
          ${optionalString cfg.managementToWan (
            mkForwardRule managementInterfaces wanInterfaces "accept"
          )}
          ${
            if cfg.allowTrustedInterconnect && managementInterfaces != [ ] then
              ''
                iifname ${maybeSet managementInterfaces} oifname ${maybeSet trustedInterfaces} accept
              ''
            else
              ""
          }
          ${cfg.extraMgmtInRules}
        }

        chain input {
          type filter hook input priority 0; policy drop;

          ${cfg.extraInputEarlyRules}
          ${optionalString cfg.flowLogging.enable "jump flow-logger"}
          ct state {established, related} ${cnt}accept
          iifname "lo" ${cnt}accept

          ip protocol icmp ${cnt}accept
          ${optionalString cfg.enableIpv6 "ip6 nexthdr icmpv6 ${cnt}accept"}

          ${optionalString (wanInterfaces != [ ]) "iifname ${maybeSet wanInterfaces} jump WAN_LOCAL"}
          ${optionalString (lanInterfaces != [ ]) "iifname ${maybeSet lanInterfaces} jump LAN_LOCAL"}
          ${optionalString (
            managementInterfaces != [ ]
          ) "iifname ${maybeSet managementInterfaces} jump MGMT_LOCAL"}

          ${concatMapStrings (iface: ''
            iifname "${iface}" ${cnt}accept
          '') allOverlayInterfaces}

          ${cfg.extraInputRules}

          ${
            if cfg.loggingRateLimit.enable then
              ''
                limit rate ${cfg.loggingRateLimit.rate} burst ${toString cfg.loggingRateLimit.burst} packets log prefix "${cfg.inputLogPrefix}" level info flags all
              ''
            else
              ''
                log prefix "${cfg.inputLogPrefix}" level info flags all
              ''
          }
          ${cnt}drop
        }

        chain forward {
          type filter hook forward priority 0; policy drop;

          ${optionalString cfg.flowLogging.enable "jump flow-logger"}
          ct state {established, related} ${cnt}accept
          ct state invalid log prefix "${cfg.invalidLogPrefix}" level info flags all
          ct state invalid ${cnt}drop

          ${cfg.extraForwardEarlyRules}
          ${optionalString (wanInterfaces != [ ]) "iifname ${maybeSet wanInterfaces} jump WAN_IN"}
          ${optionalString (lanInterfaces != [ ]) "iifname ${maybeSet lanInterfaces} jump LAN_IN"}
          ${optionalString (
            managementInterfaces != [ ]
          ) "iifname ${maybeSet managementInterfaces} jump MGMT_IN"}

          ${optionalString (allOverlayInterfaces != [ ] && allRouterInterfaces != [ ]) (
            concatMapStrings (iface: ''
              iifname "${iface}" oifname ${maybeSet allRouterInterfaces} ${cnt}accept
              ${optionalString (trustedInterfaces != [ ]) ''
                iifname ${maybeSet trustedInterfaces} oifname "${iface}" ${cnt}accept
              ''}
            '') allOverlayInterfaces
          )}

          ${cfg.extraForwardRules}

          ${
            if cfg.loggingRateLimit.enable then
              ''
                limit rate ${cfg.loggingRateLimit.rate} burst ${toString cfg.loggingRateLimit.burst} packets log prefix "${cfg.forwardLogPrefix}" level info flags all
              ''
            else
              ''
                log prefix "${cfg.forwardLogPrefix}" level info flags all
              ''
          }
          ${cnt}drop
        }

        chain output {
          type filter hook output priority 0; policy accept;
          ${cfg.extraOutputEarlyRules}
          ${cfg.extraOutputRules}
          ${cnt}accept
        }
      }

      table ip nat {
        chain postrouting {
          type nat hook postrouting priority 100; policy accept;
          ${optionalString cfg.enableIpv4Masquerade ''
            oifname ${maybeSet wanInterfaces} masquerade
          ''}
          ${optionalString (cfg.enableNat64Masquerade && config.services.router-nat64.enable or false) ''
            ip saddr ${config.services.router-nat64.ipv4Pool} oifname ${maybeSet wanInterfaces} masquerade
          ''}
          ${optionalString
            (cfg.hairpinNat.enable && trustedInterfaces != [ ] && effectiveHairpinCidrs != [ ])
            ''
              iifname ${maybeSet trustedInterfaces} oifname ${maybeSet trustedInterfaces} ip daddr { ${cidrSet effectiveHairpinCidrs} } masquerade
            ''
          }
        }
      }

      table ip6 nat {
        chain postrouting {
          type nat hook postrouting priority 100; policy accept;
          ${
            let
              masqIfaces = filterAttrs (_name: iface: iface.ipv6Masquerade) routedIfaces;
              mkMasqRule = _name: iface: ''
                iifname "${iface.device}" oifname ${maybeSet (wanInterfaces ++ optional (iface.vpnExit != null) iface.vpnExit)} masquerade
              '';
            in
            concatStringsSep "\n" (mapAttrsToList mkMasqRule masqIfaces)
          }
          ${cfg.extraIpv6NatRules}
        }
        chain prerouting {
          type nat hook prerouting priority -100; policy accept;
          ${cfg.extraIpv6PreroutingRules}
        }
      }
    '';

    systemd.services.router-firewall-flowtable = mkIf cfg.flowtable.enable {
      description = "Configure nftables flowtable after interfaces are up";
      after = [
        "network-online.target"
        "nftables.service"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      # GOTCHA: the ruleset is loaded with `flush ruleset`, so every nftables
      # reload or restart drops the flowtable added here while this unit stays
      # active. Follow nftables' restarts and reloads to add it back.
      partOf = [ "nftables.service" ];
      unitConfig.ReloadPropagatedFrom = [ "nftables.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      enableStrictShellChecks = true;
      # WHY: the script is idempotent (it replaces the flowtable and its rules
      # in one transaction), so a reload is the same run.
      reload = config.systemd.services.router-firewall-flowtable.script;
      script =
        let
          flowIfaces = filter (iface: !(elem iface cfg.flowtable.excludeInterfaces)) (
            if cfg.flowtable.interfaces != [ ] then cfg.flowtable.interfaces else allRouterInterfaces
          );
          flowIfaceArgs = concatStringsSep " " (map escapeShellArg flowIfaces);
        in
        ''
          configured_ifaces=(${flowIfaceArgs})
          existing_ifaces=()
          missing_ifaces=()

          for iface in "''${configured_ifaces[@]}"; do
            if [ -e "/sys/class/net/$iface" ]; then
              existing_ifaces+=("$iface")
            else
              missing_ifaces+=("$iface")
            fi
          done

          if [ "''${#missing_ifaces[@]}" -gt 0 ]; then
            echo "router-firewall-flowtable: skipping missing interfaces: ''${missing_ifaces[*]}" >&2
          fi

          forward_chain="$(${pkgs.nftables}/bin/nft -a list chain inet filter forward)"
          stale_handles="$(
            printf '%s\n' "$forward_chain" \
              | ${pkgs.gnused}/bin/sed -nE ${escapeShellArg ''s/^[[:space:]]*(.*flow add @f comment "${flowtableRuleCommentPrefix} (tcp|udp)"|ip protocol (\{ tcp, udp \}|tcp|udp) flow add @f)[[:space:]]+# handle ([0-9]+)$/\4/p''}
          )"

          transaction_file="$(mktemp)"
          trap 'rm -f "$transaction_file"' EXIT

          if [ -n "$stale_handles" ]; then
            printf '%s\n' "$stale_handles" | while IFS= read -r handle; do
              [ -n "$handle" ] || continue
              printf 'delete rule inet filter forward handle %s\n' "$handle" >>"$transaction_file"
            done
          fi

          # WHY: replace the ingress hooks and their rule references in one
          # transaction so an existing fast path cannot retain excluded devices.
          if ${pkgs.nftables}/bin/nft list flowtable inet filter f >/dev/null 2>&1; then
            printf '%s\n' 'delete flowtable inet filter f' >>"$transaction_file"
          fi

          if [ "''${#existing_ifaces[@]}" -eq 0 ]; then
            echo "router-firewall-flowtable: no flowtable interfaces are present; removing offload" >&2
          else
            flowtable_devices="$(printf '"%s", ' "''${existing_ifaces[@]}")"
            {
              printf 'add flowtable inet filter f { hook ingress priority 0; devices = { %s }; }\n' \
                "''${flowtable_devices%, }"
              ${concatMapStringsSep "\n" (rule: ''
                printf '%s\n' ${escapeShellArg "insert rule inet filter forward ${rule}"}
              '') (reverseList flowtableInsertRules)}
            } >>"$transaction_file"
          fi

          if [ -s "$transaction_file" ]; then
            ${pkgs.nftables}/bin/nft -f "$transaction_file"
          fi
        '';
    };
  };
}
