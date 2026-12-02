{ config, lib, ... }:

with lib;

let
  cfg = config.services.router-networking;
  ipLib = import ./lib/ip.nix { inherit lib; };
  sanitizeName = name: builtins.replaceStrings [ "." ":" "@" "/" ] [ "-" "-" "-" "-" ] name;

  routeModule = types.submodule {
    options = {
      destination = mkOption {
        type = types.str;
        example = "10.10.0.0/16";
        description = "Route destination, for example 10.10.0.0/16.";
      };

      scope = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional route scope.";
      };
    };
  };

  wanModule = types.submodule {
    options = {
      device = mkOption {
        type = types.str;
        example = "ens17";
        description = "WAN interface device name.";
      };

      manageWithNetworkd = mkOption {
        type = types.bool;
        default = true;
        description = "Whether systemd-networkd should configure the WAN interface directly.";
      };

      mode = mkOption {
        type = types.enum [ "dhcp" "static" ];
        default = "dhcp";
        description = "Whether the WAN uses DHCP or a static address.";
      };

      parentDevice = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional parent interface for a VLAN-backed WAN.";
      };

      vlanId = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "Optional VLAN ID for the WAN interface.";
      };

      dhcp = mkOption {
        type = types.str;
        default = "yes";
        description = "systemd-networkd DHCP mode for the WAN interface.";
      };

      ipv6AcceptRA = mkOption {
        type = types.bool;
        default = true;
        description = "Whether to accept IPv6 router advertisements on WAN.";
      };

      dhcpv6Client = mkOption {
        type = types.str;
        default = "always";
        description = "DHCPv6 client mode when using router advertisements.";
      };

      prefixDelegationHint = mkOption {
        type = types.nullOr types.str;
        default = "::/56";
        description = "Optional DHCPv6 prefix delegation hint for the upstream.";
      };

      useAddress = mkOption {
        type = types.bool;
        default = true;
        description = "Whether to request an IPv6 address on the WAN interface.";
      };

      useDNS = mkOption {
        type = types.bool;
        default = false;
        description = "Whether to accept DNS servers from WAN DHCP/RA.";
      };

      ipv4Address = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Static IPv4 CIDR address for the WAN when mode = static.";
      };

      gateway4 = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional IPv4 default gateway for a static WAN.";
      };

      metric = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "Route metric for this WAN interface. Lower is preferred.";
      };

      dns = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "DNS servers to use on a static WAN.";
      };

      domains = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Search domains to use on a static WAN.";
      };

      privacyExtensions = mkOption {
        type = types.bool;
        default = false;
        description = "Whether the WAN interface should use temporary IPv6 addresses.";
      };

      requiredForOnline = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional systemd-networkd RequiredForOnline value for the WAN.";
      };

      extraRoutes = mkOption {
        type = types.listOf routeModule;
        default = [ ];
        example = [
          {
            destination = "172.16.0.0/12";
            scope = "link";
          }
        ];
        description = "Additional static routes installed on the WAN interface.";
      };

      mtu = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "Optional MTU for the WAN interface.";
      };

      macAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "00:11:22:33:44:55";
        description = "Optional MAC address to clone on the WAN interface.";
      };
    };
  };

  routedInterfaceModule = types.submodule {
    options = {
      device = mkOption {
        type = types.str;
        description = "Interface device name, for example ens16.";
      };

      parentDevice = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional parent interface for VLAN-backed routed segments.";
      };

      vlanId = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "Optional VLAN ID. When set, a VLAN netdev is created for this routed segment.";
      };

      ipv4Address = mkOption {
        type = types.str;
        description = "Primary IPv4 CIDR address for the routed segment.";
      };

      role = mkOption {
        type = types.enum [ "lan" "management" "opt" ];
        default = "lan";
        description = "Logical role for documentation and future consumers.";
      };

      prefixDelegationMode = mkOption {
        type = types.enum [ "slaac" "managed" ];
        default = "slaac";
        description = ''
          RA flags for the segment. `"slaac"` (M=0, O=0): clients form
          addresses from the advertised prefix. `"managed"` (M=1, O=1) tells
          clients to ask a DHCPv6 server; this flake ships none, so only use
          it with your own DHCPv6 server. Addresses still come from SLAAC
          either way. See docs/router-ipv6-downstream.md.
        '';
      };

      ipv6SubnetId = mkOption {
        type = types.nullOr (types.strMatching "(0x)?[0-9a-fA-F]{1,16}");
        default = null;
        example = "0x10";
        description = ''
          Subnet ID (hex) of this segment's /64 inside the delegated prefix
          (networkd `[DHCPPrefixDelegation] SubnetId=`). `null` lets networkd
          pick one, which can change when segments are added or removed;
          set it to keep each segment's prefix stable. Set it on every
          delegated segment or on none.
        '';
      };

      dns = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "DNS servers to advertise on the routed segment.";
      };

      domains = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Search domains to advertise on the routed segment.";
      };

      requiredForOnline = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional systemd-networkd RequiredForOnline value.";
      };

      extraRoutes = mkOption {
        type = types.listOf routeModule;
        default = [ ];
        example = [
          {
            destination = "10.42.0.0/16";
          }
        ];
        description = "Additional connected routes to install on the interface.";
      };

      ipv6Prefix = mkOption {
        type = types.str;
        default = "::/64";
        description = ''
          A static global /64 to advertise on this segment, for a prefix you
          own. The default `"::/64"` means none: the segment's /64 comes from
          the ISP delegation (`dhcpPrefixDelegation`, `ipv6SubnetId`).
        '';
      };

      ulaPrefix = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "fd42:100:1::/64";
        description = "Optional static ULA (Unique Local Address) IPv6 prefix slice to advertise alongside GUA on this segment.";
      };

      ulaAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "fd42:100:1::1/64";
        description = "Optional static ULA IPv6 CIDR address to assign to this router interface.";
      };

      ipv6OnlyPreferred = mkOption {
        type = types.bool;
        default = false;
        description = "Whether to advertise the RFC 9686 IPv6-Only Preferred option in Router Advertisements.";
      };

      ipv6SendRA = mkOption {
        type = types.bool;
        default = true;
        description = "Whether to broadcast IPv6 Router Advertisements on this interface.";
      };

      ipv6AcceptRA = mkOption {
        type = types.bool;
        default = false;
        description = "Whether to accept IPv6 router advertisements on this routed interface. Defaults to false to prevent rogue default routes and routing loops.";
      };

      dhcpPrefixDelegation = mkOption {
        type = types.bool;
        default = true;
        description = "Whether to assign delegated IPv6 prefixes to this interface via DHCPv6-PD.";
      };

      routerLifetimeSec = mkOption {
        type = types.nullOr types.int;
        default = null;
        example = 0;
        description = ''
          Lifetime in seconds of the router as a default gateway in Router Advertisements.
          Set to 0 to prevent clients from using this router as an internet default gateway.
        '';
      };

      preferredLifetimeSec = mkOption {
        type = types.int;
        default = 1800;
        description = "Preferred lifetime for advertised IPv6 prefixes.";
      };

      validLifetimeSec = mkOption {
        type = types.int;
        default = 3600;
        description = "Valid lifetime for advertised IPv6 prefixes.";
      };

      privacyExtensions = mkOption {
        type = types.bool;
        default = false;
        description = "Whether the router interface should request temporary IPv6 addresses.";
      };

      mtu = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "Optional MTU for the routed interface.";
      };

      policyRouting = {
        enable = mkEnableOption "policy-based routing for this interface";
        table = mkOption {
          type = types.int;
          default = 100;
          description = "Routing table ID for this interface's traffic.";
        };
        rules = mkOption {
          type = types.listOf (types.submodule {
            options = {
              to = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Destination prefix for the rule.";
              };
              table = mkOption {
                type = types.int;
                description = "Routing table to look up.";
              };
              priority = mkOption {
                type = types.int;
                default = 100;
                description = "Rule priority.";
              };
            };
          });
          default = [ ];
          description = "Additional policy routing rules for this interface.";
        };
      };

      vpnExit = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "tailscale0";
        description = "Route all IPv6 traffic from this segment through the specified VPN interface.";
      };

      ipv6Masquerade = mkOption {
        type = types.bool;
        default = false;
        description = "Enable IPv6 masquerade (NAT66) for traffic exiting via vpnExit or WAN.";
      };

      pvd = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            identifier = mkOption {
              type = types.str;
              example = "pvd.example.com";
              description = "The FQDN identifying the Provisioning Domain (RFC 8801).";
            };

            hFlag = mkOption {
              type = types.bool;
              default = false;
              description = "Set the H-flag to indicate Additional Information is available via HTTPS.";
            };

            sequenceNumber = mkOption {
              type = types.int;
              default = 1;
              description = "Sequence number for Additional Information updates.";
            };
          };
        });
        default = null;
        description = "DEPRECATED: Use pvds instead. Primary Provisioning Domain (PvD) configuration for this segment.";
      };

      pvds = mkOption {
        type = types.listOf (types.submodule {
          options = {
            identifier = mkOption {
              type = types.str;
              example = "pvd.example.com";
              description = "The FQDN identifying the Provisioning Domain (RFC 8801).";
            };

            hFlag = mkOption {
              type = types.bool;
              default = false;
              description = "Set the H-flag to indicate Additional Information is available via HTTPS.";
            };

            sequenceNumber = mkOption {
              type = types.int;
              default = 1;
              description = "Sequence number for Additional Information updates.";
            };
          };
        });
        default = [ ];
        description = "List of Provisioning Domains (PvDs) to advertise on this segment (RFC 8801).";
      };
    };
  };

  mkRoute = route:
    {
      Destination = route.destination;
    }
    // optionalAttrs (route.scope != null) {
      Scope = route.scope;
    };

  mkVlanNetdev = item: {
    netdevConfig = {
      Kind = "vlan";
      Name = item.child;
    };
    vlanConfig.Id = item.vlanId;
  };

  routedVlanDefinitions =
    filter (item: item != null) (
      mapAttrsToList (_name: iface:
        if iface.vlanId != null then
          {
            key = "05-router-vlan-${sanitizeName iface.device}";
            parent = iface.parentDevice;
            child = iface.device;
            vlanId = iface.vlanId;
          }
        else
          null
      ) cfg.routedInterfaces
    );

  wanVlanDefinitions =
    filter (item: item != null) (
      mapAttrsToList (name: wanCfg:
        if wanCfg.vlanId != null then
          {
            key = "04-router-vlan-${sanitizeName wanCfg.device}";
            parent = wanCfg.parentDevice;
            child = wanCfg.device;
            vlanId = wanCfg.vlanId;
          }
        else
          null
      ) effectiveWans
    );

  vlanDefinitions = wanVlanDefinitions ++ routedVlanDefinitions;

  parentVlans =
    foldl'
      (acc: item: acc // { ${item.parent} = (acc.${item.parent} or [ ]) ++ [ item.child ]; })
      { }
      vlanDefinitions;

  mkParentVlanNetwork = parent: children: {
    matchConfig.Name = parent;
    networkConfig.VLAN = unique children;
    linkConfig.RequiredForOnline = "no";
  };

  effectiveWans = { primary = cfg.wan; } // cfg.wans;

  routedPrefixes = flatten (mapAttrsToList (name: iface:
    [
      { id = "routedInterfaces.${name} (ipv4Address)"; cidr = iface.ipv4Address; interface = name; }
    ]
    ++ (map (r: { id = "routedInterfaces.${name}.extraRoute (${r.destination})"; cidr = r.destination; interface = name; }) iface.extraRoutes)
    ++ (optional (iface.ulaAddress != null) { id = "routedInterfaces.${name} (ulaAddress)"; cidr = iface.ulaAddress; interface = name; })
    ++ (optional (iface.ulaPrefix != null && iface.ulaAddress == null) { id = "routedInterfaces.${name} (ulaPrefix)"; cidr = iface.ulaPrefix; interface = name; })
  ) cfg.routedInterfaces);

  staticWanPrefixes = flatten (mapAttrsToList (name: wan:
    (optional (wan.mode == "static" && wan.ipv4Address != null) {
      id = "wanInterfaces.${name} (ipv4Address)";
      cidr = wan.ipv4Address;
      interface = "wan-${name}";
    })
    ++ (map (r: { id = "wanInterfaces.${name}.extraRoute (${r.destination})"; cidr = r.destination; interface = "wan-${name}"; }) wan.extraRoutes)
  ) effectiveWans);

  allRoutedPrefixes = routedPrefixes ++ staticWanPrefixes;
  rawCollisions = ipLib.findOverlaps allRoutedPrefixes;
  subnetCollisions = filter (c: c.a.interface != c.b.interface) rawCollisions;

  mkWanNetwork = name: wanCfg: {
    matchConfig.Name = wanCfg.device;
    address =
      optional
        (wanCfg.mode == "static" && wanCfg.ipv4Address != null)
        wanCfg.ipv4Address;
    routes =
      (optional
        (wanCfg.mode == "static" && wanCfg.gateway4 != null)
        (
          {
            Destination = "0.0.0.0/0";
            Gateway = wanCfg.gateway4;
          }
          // optionalAttrs (wanCfg.metric != null) { Metric = wanCfg.metric; }
        ))
      ++ map mkRoute wanCfg.extraRoutes;
    linkConfig =
      optionalAttrs (wanCfg.requiredForOnline != null) {
        RequiredForOnline = wanCfg.requiredForOnline;
      }
      // optionalAttrs (wanCfg.mtu != null) {
        MTUBytes = toString wanCfg.mtu;
      }
      // optionalAttrs (wanCfg.macAddress != null) {
        MACAddress = wanCfg.macAddress;
      };
    networkConfig =
      {
        DHCP = if wanCfg.mode == "dhcp" then wanCfg.dhcp else "no";
        IPv6AcceptRA = wanCfg.ipv6AcceptRA;
        IPv6PrivacyExtensions = if wanCfg.privacyExtensions then "kernel" else "no";
      }
      // optionalAttrs (wanCfg.mode == "static" && wanCfg.dns != [ ]) { DNS = wanCfg.dns; }
      // optionalAttrs (wanCfg.mode == "static" && wanCfg.domains != [ ]) { Domains = wanCfg.domains; };
    dhcpConfig = mkIf (wanCfg.mode == "dhcp") (
      optionalAttrs (wanCfg.metric != null) {
        RouteMetric = wanCfg.metric;
      }
    );
    dhcpV6Config =
      optionalAttrs (wanCfg.prefixDelegationHint != null) {
        PrefixDelegationHint = wanCfg.prefixDelegationHint;
      }
      // {
        UseAddress = wanCfg.useAddress;
      };
    ipv6AcceptRAConfig = {
      DHCPv6Client = wanCfg.dhcpv6Client;
      UseDNS = wanCfg.useDNS;
    } // optionalAttrs (wanCfg.metric != null) {
      RouteMetric = wanCfg.metric;
    };
  };

  mkRoutedInterface = name: iface: {
    matchConfig.Name = iface.device;
    address = [ iface.ipv4Address ] ++ optional (iface.ulaAddress != null) iface.ulaAddress;
    routes = (map mkRoute iface.extraRoutes)
      ++ (optional (iface.vpnExit != null) {
        Gateway = "::"; # Special value for "on-link" if no gateway is known? No, we want dev.
        GatewayOnLink = true;
        Destination = "::/0";
        Table = 200;
      });
    linkConfig =
      optionalAttrs (iface.requiredForOnline != null) {
        RequiredForOnline = iface.requiredForOnline;
      }
      // optionalAttrs (iface.mtu != null) {
        MTUBytes = toString iface.mtu;
      };
    networkConfig =
      {
        DHCPServer = mkDefault false;
        IPv6SendRA = iface.ipv6SendRA;
        DHCPPrefixDelegation = iface.dhcpPrefixDelegation;
        IPv6AcceptRA = iface.ipv6AcceptRA;
        IPv6PrivacyExtensions = if iface.privacyExtensions then "kernel" else "no";
      }
      // optionalAttrs (iface.dns != [ ]) { DNS = iface.dns; }
      // optionalAttrs (iface.domains != [ ]) { Domains = iface.domains; };
    dhcpPrefixDelegationConfig = optionalAttrs (iface.ipv6SubnetId != null) {
      SubnetId = iface.ipv6SubnetId;
    };
    ipv6SendRAConfig =
      (if iface.prefixDelegationMode == "managed" then
        {
          Managed = true;
          OtherInformation = true;
          EmitDNS = iface.dns != [ ];
        }
      else
        {
          Managed = false;
          OtherInformation = false;
          EmitDNS = iface.dns != [ ];
        })
      // optionalAttrs iface.ipv6OnlyPreferred {
        IPv6OnlyPreferred = true;
      }
      // optionalAttrs (iface.routerLifetimeSec != null) {
        RouterLifetimeSec = iface.routerLifetimeSec;
      };
    extraConfig =
      let
        allPvds = iface.pvds ++ (optional (iface.pvd != null) iface.pvd);
        mkPvDSection = pvd: ''
          [IPv6PvD]
          Identifier=${pvd.identifier}
          HFlag=${if pvd.hFlag then "yes" else "no"}
          SequenceNumber=${toString pvd.sequenceNumber}
        '';
      in
      (optionalString (allPvds != [ ]) ''
        [IPv6SendRA]
        PvD=yes

        ${concatMapStrings mkPvDSection allPvds}
      '');
    # GOTCHA: the "::/64" default is networkd's null prefix; a section with
    # it is ignored with a warning. Delegated /64s come from
    # DHCPPrefixDelegation, so only static prefixes need a section.
    ipv6Prefixes = optional (iface.ipv6Prefix != "::/64") {
      Prefix = iface.ipv6Prefix;
      PreferredLifetimeSec = iface.preferredLifetimeSec;
      ValidLifetimeSec = iface.validLifetimeSec;
    } ++ optional (iface.ulaPrefix != null) {
      Prefix = iface.ulaPrefix;
      PreferredLifetimeSec = iface.preferredLifetimeSec;
      ValidLifetimeSec = iface.validLifetimeSec;
    };
    routingPolicyRules =
      (optional iface.policyRouting.enable
        {
          IncomingInterface = iface.device;
          Table = iface.policyRouting.table;
          Priority = 100;
        }
      )
      ++ (optional (iface.vpnExit != null)
        {
          IncomingInterface = iface.device;
          Table = 200; # Use table 200 for VPN exit traffic
          Priority = 50; # Higher priority than default PBR
        }
      )
      ++ (map
        (rule: {
          IncomingInterface = iface.device;
          Table = rule.table;
          Priority = rule.priority;
        } // optionalAttrs (rule.to != null) {
          To = rule.to;
        })
        iface.policyRouting.rules);
  };
in
{
  options.services.router-networking = {
    enable = mkEnableOption "router-focused systemd-networkd configuration";

    useNetworkd = mkOption {
      type = types.bool;
      default = true;
      description = "Enable systemd-networkd and disable generic DHCP management.";
    };

    waitOnline = mkOption {
      type = types.bool;
      default = true;
      description = "Enable systemd-networkd-wait-online.";
    };

    wan = mkOption {
      type = wanModule;
      description = "Primary WAN interface configuration.";
    };

    wans = mkOption {
      type = types.attrsOf wanModule;
      default = { };
      description = "Additional WAN interfaces for multi-WAN setups.";
    };

    routedInterfaces = mkOption {
      type = types.attrsOf routedInterfaceModule;
      default = { };
      description = "Routed downstream interfaces that should receive IPv6 prefix delegation and router advertisements.";
    };

    networkNames = mkOption {
      type = types.submodule {
        options = {
          wan = mkOption {
            type = types.attrsOf types.str;
            readOnly = true;
            description = "Generated systemd.network.networks keys for networkd-managed WANs, keyed by WAN name.";
          };
          routed = mkOption {
            type = types.attrsOf types.str;
            readOnly = true;
            description = "Generated systemd.network.networks keys for routed interfaces, keyed by interface name.";
          };
        };
      };
      default =
        if cfg.enable then
          {
            wan = mapAttrs (name: _: "10-router-wan-${name}") (
              filterAttrs (_name: wanCfg: wanCfg.manageWithNetworkd) effectiveWans
            );
            routed = mapAttrs (name: _: "20-router-${name}") cfg.routedInterfaces;
          }
        else
          {
            wan = { };
            routed = { };
          };
      readOnly = true;
      description = "Generated systemd.network.networks unit names exported for cross-module consumers such as router-ha.";
    };
  };

  config = mkIf cfg.enable {
    # WHY: networkd has no DHCPv6 server; the M flag sends clients to one
    # nobody runs. docs/router-ipv6-downstream.md
    warnings = mapAttrsToList (
      name: _:
      "router-networking.routedInterfaces.${name}.prefixDelegationMode = \"managed\" sets the RA managed flag, but this flake runs no DHCPv6 server; clients still use SLAAC. Use \"slaac\" unless you run your own DHCPv6 server (docs/router-ipv6-downstream.md)."
    ) (filterAttrs (_: iface: iface.prefixDelegationMode == "managed" && iface.ipv6SendRA) cfg.routedInterfaces);

    assertions =
      [
        {
          assertion =
            let
              ids = map (i: toLower (removePrefix "0x" i.ipv6SubnetId)) (
                filter (i: i.ipv6SubnetId != null && i.dhcpPrefixDelegation) (attrValues cfg.routedInterfaces)
              );
              norm = map (i: let t = builtins.match "0*(.+)" i; in if t == null then "0" else head t) ids;
            in
            allUnique norm;
          message = "router-networking.routedInterfaces: ipv6SubnetId values must be unique.";
        }
        {
          # WHY: networkd keeps an automatic subnet ID across reloads, so a
          # newly pinned ID can collide with one it already gave another
          # segment, and both would advertise the same /64.
          assertion =
            let
              pd = filter (i: i.dhcpPrefixDelegation) (attrValues cfg.routedInterfaces);
            in
            all (i: i.ipv6SubnetId == null) pd || all (i: i.ipv6SubnetId != null) pd;
          message = "router-networking.routedInterfaces: once one segment sets ipv6SubnetId, every segment with dhcpPrefixDelegation must set one (mixing pinned and automatic IDs can assign the same /64 twice).";
        }
        {
          assertion = cfg.wan.vlanId == null || cfg.wan.parentDevice != null;
          message = "router-networking.wan.parentDevice must be set when wan.vlanId is used.";
        }
        {
          assertion =
            cfg.wan.mode != "static"
            || (cfg.wan.ipv4Address != null && cfg.wan.gateway4 != null);
          message = "router-networking.wan.ipv4Address and wan.gateway4 must be set when wan.mode = static.";
        }
      ]
      ++ (map (c: {
        assertion = false;
        message = "Subnet overlap detected between ${c.a.id} [${c.a.cidr}] and ${c.b.id} [${c.b.cidr}]. Routed and static WAN prefixes must be pairwise non-overlapping.";
      }) subnetCollisions)
      ++ mapAttrsToList
        (name: iface: {
          assertion = iface.vlanId == null || iface.parentDevice != null;
          message = "router-networking.routedInterfaces.${name}.parentDevice must be set when vlanId is used.";
        })
        cfg.routedInterfaces
      ++ (flatten (mapAttrsToList (name: iface:
        if iface.parentDevice != null && iface.mtu != null then
          let
            matchingRouted = filterAttrs (_n: p: p.device == iface.parentDevice) cfg.routedInterfaces;
            matchingWans = filterAttrs (_n: p: p.device == iface.parentDevice) effectiveWans;
            parentMtu =
              if matchingRouted != { } then (head (attrValues matchingRouted)).mtu
              else if matchingWans != { } then (head (attrValues matchingWans)).mtu
              else null;
          in
            if parentMtu != null then [
              {
                assertion = iface.mtu <= parentMtu;
                message = "VLAN MTU invariant violated: ${name} MTU (${toString iface.mtu}) exceeds parent device ${iface.parentDevice} MTU (${toString parentMtu}).";
              }
            ] else [ ]
        else [ ]
      ) cfg.routedInterfaces));

    networking.useNetworkd = mkIf cfg.useNetworkd true;
    networking.useDHCP = mkIf cfg.useNetworkd false;
    systemd.network.enable = mkIf cfg.useNetworkd true;
    systemd.network.wait-online.enable = cfg.waitOnline;

    boot.kernel.sysctl = {
      "net.ipv4.ip_forward" = mkDefault 1;
      "net.ipv6.conf.all.forwarding" = mkDefault 1;
    };

    systemd.network.netdevs =
      listToAttrs (
        map (item: nameValuePair item.key (mkVlanNetdev item)) vlanDefinitions
      );

    systemd.network.networks =
      (mapAttrs' (name: wanCfg:
        nameValuePair "10-router-wan-${name}" (mkWanNetwork name wanCfg)
      ) (filterAttrs (_name: wanCfg: wanCfg.manageWithNetworkd) effectiveWans))
      // mapAttrs'
        (parent: children:
          nameValuePair "08-router-parent-${sanitizeName parent}" (mkParentVlanNetwork parent children)
        )
        parentVlans
      // mapAttrs' (name: iface: nameValuePair "20-router-${name}" (mkRoutedInterface name iface)) cfg.routedInterfaces
      // (
        let
          vpnExits = unique (
            filter (v: v != null) (mapAttrsToList (_name: iface: iface.vpnExit) cfg.routedInterfaces)
          );
          mkVpnExitNetwork = ifaceName: {
            matchConfig.Name = ifaceName;
            routes = [
              {
                Destination = "::/0";
                Table = 200;
              }
            ];
            # Don't try to manage the interface itself, just add routes when it appears
            linkConfig.RequiredForOnline = "no";
            networkConfig.KeepConfiguration = "yes";
          };
        in
        listToAttrs (map (v: nameValuePair "30-router-vpn-exit-${sanitizeName v}" (mkVpnExitNetwork v)) vpnExits)
      );
  };
}
