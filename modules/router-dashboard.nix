# Router web dashboard with real-time traffic monitoring
# Enhanced version with Chart.js graphs and modular widgets
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

with lib;

let
  cfg = config.services.router-dashboard;
  fail2banSnapshotFile = "/run/router-dashboard/fail2ban-status.json";
  keaLeaseSnapshotFile = "/run/router-dashboard/kea-dhcp4.leases";
  topologyPortType = types.submodule {
    options = {
      name = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "gi5";
        description = ''
          Port name shown on the map. On the observer it is the interface
          name, and its carrier is read from the kernel.
        '';
      };
      ifIndex = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 43;
        description = "SNMP ifIndex of the port, to read its link state from Prometheus.";
      };
    };
  };
  mkTopologyPort = description: mkOption {
    type = topologyPortType;
    default = { };
    inherit description;
  };
  topologyNodes = cfg.topology.nodes;
  topologyNames = attrNames topologyNodes;
  # Following uplinks from a node must end within as many steps as there are nodes.
  topologyHasCycle =
    let
      ends = steps: name:
        let uplink = topologyNodes.${name}.uplink or null;
        in uplink == null || (steps > 0 && ends (steps - 1) uplink.node);
    in
    !(all (ends (length topologyNames)) topologyNames);
  clientsSeenStateFile = "/var/lib/router-dashboard/clients-seen.json";
  topTalkersStateFile = "/var/lib/router-dashboard/top-talkers.json";
  topTalkersTable = "router-accounting";
  # The health summary queries the local Prometheus when this host runs one.
  prometheusCfg = config.services.prometheus;
  derivedPrometheusUrl =
    if !prometheusCfg.enable then
      null
    else
      let
        listen = prometheusCfg.listenAddress;
        host =
          if elem listen [ "" "0.0.0.0" "::" "[::]" ] then "127.0.0.1"
          else if hasInfix ":" listen && !(hasPrefix "[" listen) then "[${listen}]"
          else listen;
        # GOTCHA: webExternalUrl with a path moves the whole API under that
        # path (Prometheus derives --web.route-prefix from it).
        pathMatch =
          if prometheusCfg.webExternalUrl == null then null
          else builtins.match "[A-Za-z][A-Za-z0-9+.-]*://[^/]+(/.*[^/])?/?" prometheusCfg.webExternalUrl;
        prefix = if pathMatch == null || head pathMatch == null then "" else head pathMatch;
      in
      "http://${host}:${toString prometheusCfg.port}${prefix}";
  # Root-published, group-readable copy of the Technitium runtime automation
  # token. The source lives in Technitium's DynamicUser state directory
  # (/var/lib/private, 0700) as a root-only 0400 file, which the unprivileged
  # dashboard user cannot read.
  technitiumTokenSnapshotFile = "/run/router-dashboard/technitium-api-token";
  technitiumRuntimeApiTokenPath = "/var/lib/private/technitium-dns-server/nix-router-api-token";
  normalizedServiceControlServices = map (
    entry:
    let
      unit = if hasSuffix ".service" entry.unit then entry.unit else "${entry.unit}.service";
    in
    {
      name = entry.name;
      inherit unit;
      allowedActions = [ "restart" ];
    }
  ) cfg.serviceControl.services;
  monitoredServiceNames =
    cfg.services
    ++ optional (config.services.router-nat64.enable or false) "tayga"
    ++ optionals (config.services.router-clat.enable or false) [ "router-clat-tayga" "router-clat-dns" ]
    ++ optional (config.services.router-dns64.enable or false) "unbound"
    ++ optional (config.services.router-mdns.enable or false) "avahi-daemon"
    ++ optional (config.services.router-upnp.enable or false) "miniupnpd"
    ++ optional (config.services.router-bgp.enable or false) "frr";
  dashboardMutationAuthTokenFile = cfg.mutationAuth.tokenFile;
  hasRouterOption = path: hasAttrByPath path options;
  hasRouterNetworking = hasRouterOption [ "services" "router-networking" "routedInterfaces" ];
  hasRouterDhcp = hasRouterOption [ "services" "router-dhcp" "interfaces" ];
  hasRouterKea = hasRouterOption [ "services" "router-kea" "dhcp4" "subnet" ];
  hasRouterTechnitium = hasRouterOption [ "services" "router-technitium" "scopes" ];
  optimizationInterfaces =
    if hasRouterOption [ "services" "router-optimizations" "interfaces" ] then
      config.services.router-optimizations.interfaces or { }
    else
      { };
  routedInterfaces = if hasRouterNetworking then config.services.router-networking.routedInterfaces or { } else { };
  routerDhcpCfg = if hasRouterDhcp then config.services.router-dhcp else null;
  routerDhcpEffectiveInterfaces =
    if !hasRouterDhcp || !(routerDhcpCfg.enable or false) then
      { }
    else if routerDhcpCfg.interfaces != { } || !(routerDhcpCfg.autoInterfacesFromNetworking or true) then
      filterAttrs (_name: iface: iface.enable) (routerDhcpCfg.interfaces or { })
    else
      mapAttrs (_name: _iface: {
        enable = true;
        poolOffset = 100;
        poolSize = 100;
        defaultLeaseTimeSec = 3600;
        maxLeaseTimeSec = 43200;
        dns = null;
        emitDns = true;
        emitRouter = true;
        staticLeases = [ ];
        extraDhcpServerConfig = { };
      }) (
        filterAttrs (_name: iface: elem iface.role (routerDhcpCfg.matchRoles or [ ])) routedInterfaces
      );

  parseInt = s: builtins.fromJSON s;

  parseIPv4 =
    ip:
    let
      octets = splitString "." ip;
      parsedOctets = map parseInt octets;
      validOctets = all (o: o >= 0 && o <= 255) parsedOctets;
    in
    assert length octets == 4;
    assert validOctets;
    ((elemAt parsedOctets 0) * 16777216)
    + ((elemAt parsedOctets 1) * 65536)
    + ((elemAt parsedOctets 2) * 256)
    + (elemAt parsedOctets 3);

  mod = a: b: a - ((builtins.div a b) * b);

  intOctet = divisor: value: builtins.toString (mod (builtins.div value divisor) 256);

  renderIPv4 =
    value:
    concatStringsSep "." [
      (intOctet 16777216 value)
      (intOctet 65536 value)
      (intOctet 256 value)
      (builtins.toString (mod value 256))
    ];

  pow2 = n: if n == 0 then 1 else 2 * pow2 (n - 1);

  parseCidr =
    cidr:
    let
      parts = splitString "/" cidr;
      address = elemAt parts 0;
      prefixLength = parseInt (elemAt parts 1);
      hostCount = pow2 (32 - prefixLength);
      network = builtins.div (parseIPv4 address) hostCount * hostCount;
    in
    assert length parts == 2;
    assert prefixLength >= 0 && prefixLength <= 32;
    {
      inherit address prefixLength hostCount network;
      broadcast = network + hostCount - 1;
      cidr = "${renderIPv4 network}/${toString prefixLength}";
    };

  addToIPv4 = ip: delta: renderIPv4 (parseIPv4 ip + delta);

  netmaskPrefixBits = {
    "0" = 0;
    "128" = 1;
    "192" = 2;
    "224" = 3;
    "240" = 4;
    "248" = 5;
    "252" = 6;
    "254" = 7;
    "255" = 8;
  };

  prefixFromNetmask =
    netmask:
    let
      octets = splitString "." netmask;
      prefixBits = map (octet: netmaskPrefixBits.${octet} or (throw "Invalid IPv4 subnet mask octet `${octet}` in `${netmask}`")) octets;
      contiguousTail =
        let
          go =
            remaining: seenTail:
            if remaining == [ ] then
              true
            else
              let
                current = builtins.head remaining;
                rest = builtins.tail remaining;
              in
              if seenTail then
                current == 0 && go rest true
              else if current == 8 then
                go rest false
              else
                go rest true;
        in
        go prefixBits false;
    in
    assert length octets == 4;
    assert contiguousTail;
    builtins.foldl' (sum: bits: sum + bits) 0 prefixBits;

  sortById = builtins.sort (a: b: a.id < b.id);
  sortByAddress = builtins.sort (a: b: (parseIPv4 a.address) < (parseIPv4 b.address));

  mkProvenance = moduleName: optionPath: {
    module = moduleName;
    path = optionPath;
    authority = "declarative";
  };

  mkRoutedDynamicPool =
    parsed: dhcpIface:
    let
      start = parsed.network + dhcpIface.poolOffset;
      end = start + dhcpIface.poolSize - 1;
    in
    assert dhcpIface.poolOffset >= 0;
    assert dhcpIface.poolSize > 0;
    assert start >= parsed.network;
    assert end <= parsed.broadcast;
    {
      start = renderIPv4 start;
      end = renderIPv4 end;
    };

  routedSubnetEntries = mapAttrsToList (
    name: iface:
    let
      parsed = parseCidr iface.ipv4Address;
      dhcpIface = routerDhcpEffectiveInterfaces.${name} or null;
    in
    {
      id = "routed:${name}";
      key = name;
      label = name;
      cidr = parsed.cidr;
      gatewayAddress = parsed.address;
      interface = {
        device = iface.device;
        role = iface.role;
      };
      dnsServers = iface.dns or [ ];
      searchDomains = iface.domains or [ ];
      dhcpBackend = if dhcpIface != null then "router-dhcp" else null;
      dynamicPools =
        if dhcpIface != null then
          [
            (mkRoutedDynamicPool parsed dhcpIface)
          ]
        else
          [ ];
      provenance = [
        (mkProvenance "router-networking" "services.router-networking.routedInterfaces.${name}")
      ];
    }
  ) routedInterfaces;

  keaSubnetEntries =
    if hasRouterKea && (config.services.router-kea.enable or false) then
      [
        {
          id = "kea:dhcp4";
          key = "kea-dhcp4";
          label = "kea-dhcp4";
          cidr = config.services.router-kea.dhcp4.subnet;
          gatewayAddress = config.services.router-kea.dhcp4.gatewayAddress;
          interface = null;
          dnsServers = config.services.router-kea.dhcp4.dnsServers;
          searchDomains = config.services.router-kea.dhcp4.searchDomains;
          dhcpBackend = "kea";
          dynamicPools = map (pool: {
            start = pool.start;
            end = pool.end;
          }) config.services.router-kea.dhcp4.poolRanges;
          provenance = [
            (mkProvenance "router-kea" "services.router-kea.dhcp4")
          ];
        }
      ]
    else
      [ ];

  technitiumSubnetEntries =
    if hasRouterTechnitium && (config.services.router-technitium.enable or false) then
      mapAttrsToList (
        name: scope:
        let
          prefixLength = prefixFromNetmask scope.subnetMask;
          cidr = (parseCidr "${scope.startingAddress}/${toString prefixLength}").cidr;
        in
        {
          id = "technitium:${name}";
          key = name;
          label = name;
          inherit cidr;
          gatewayAddress = scope.routerAddress;
          interface = null;
          dnsServers = scope.dnsServers;
          searchDomains =
            optional (scope.domainName != null) scope.domainName
            ++ scope.domainSearchList;
          dhcpBackend = "technitium";
          dynamicPools = [
            {
              start = scope.startingAddress;
              end = scope.endingAddress;
            }
          ];
          provenance = [
            (mkProvenance "router-technitium" "services.router-technitium.scopes.${name}")
          ];
        }
      ) (config.services.router-technitium.scopes or { })
    else
      [ ];

  inventorySubnets = sortById (routedSubnetEntries ++ keaSubnetEntries ++ technitiumSubnetEntries);

  subnetIdForAddress =
    address:
    let
      ipInt = parseIPv4 address;
      matches = filter (
        subnet:
        let
          parsed = parseCidr subnet.cidr;
        in
        ipInt >= parsed.network && ipInt <= parsed.broadcast
      ) inventorySubnets;
      routedMatches = filter (subnet: strings.hasPrefix "routed:" subnet.id) matches;
    in
    if routedMatches != [ ] then
      (builtins.head routedMatches).id
    else if matches != [ ] then
      (builtins.head matches).id
    else
      null;

  routerDhcpReservations =
    if hasRouterDhcp && (routerDhcpCfg.enable or false) then
      flatten (mapAttrsToList (
        ifaceName: ifaceCfg:
        map (
          lease:
          {
            id = "router-dhcp:${ifaceName}:${lease.address}";
            label = if lease.hostname != null then lease.hostname else lease.address;
            hostname = lease.hostname;
            ipv4Address = lease.address;
            macAddress = lease.macAddress;
            subnetRef = subnetIdForAddress lease.address;
            sourceKind = "router-dhcp-static-lease";
            provenance = [
              (mkProvenance "router-dhcp" "services.router-dhcp.interfaces.${ifaceName}.staticLeases")
            ];
          }
        ) ifaceCfg.staticLeases
      ) routerDhcpEffectiveInterfaces)
    else
      [ ];

  keaReservations =
    if hasRouterKea && (config.services.router-kea.enable or false) then
      map (
        reservation:
        {
          id = "kea:${reservation.ip-address}";
          label = if reservation.hostname != null then reservation.hostname else reservation.ip-address;
          hostname = reservation.hostname;
          ipv4Address = reservation.ip-address;
          macAddress = reservation.hw-address;
          subnetRef = subnetIdForAddress reservation.ip-address;
          sourceKind = "kea-reservation";
          provenance = [
            (mkProvenance "router-kea" "services.router-kea.dhcp4.reservations")
          ];
        }
      ) config.services.router-kea.dhcp4.reservations
    else
      [ ];

  technitiumReservations =
    if hasRouterTechnitium && (config.services.router-technitium.enable or false) then
      mapAttrsToList (
        name: reservation:
        {
          id = "technitium:${name}";
          label =
            if reservation.hostName != null then
              reservation.hostName
            else
              name;
          hostname = reservation.hostName;
          ipv4Address = reservation.ipAddress;
          macAddress = reservation.macAddress;
          subnetRef = subnetIdForAddress reservation.ipAddress;
          sourceKind = "technitium-reservation";
          provenance = [
            (mkProvenance "router-technitium" "services.router-technitium.dhcpReservations.${name}")
          ];
        }
      ) (config.services.router-technitium.dhcpReservations or { })
    else
      [ ];

  inventoryHosts = sortById (routerDhcpReservations ++ keaReservations ++ technitiumReservations);

  inventoryReservedAddresses = sortByAddress (map (
    host:
    {
      address = host.ipv4Address;
      label = host.label;
      hostRef = host.id;
      subnetRef = host.subnetRef;
      sourceKind = host.sourceKind;
      provenance = host.provenance;
    }
  ) inventoryHosts);

  # --- Interface-centric inventory entries ---

  networkingCfg = if hasRouterNetworking then config.services.router-networking else null;

  wanInterfaceEntries =
    if networkingCfg == null then [ ]
    else
      let
        mkWanEntry = name: wan: {
          id = "wan:${name}";
          name = name;
          device = wan.device;
          kind =
            if wan.vlanId != null then "vlan"
            else "physical";
          role = "wan";
          parentDevice = wan.parentDevice;
          vlanId = wan.vlanId;
          ipv4Address = wan.ipv4Address;
          ipv6Prefix = null;
          mtu = wan.mtu;
          subnetRefs = [ ];
          provenance = [
            (mkProvenance "router-networking" "services.router-networking.${if name == "wan" then "wan" else "wans.${name}"}")
          ];
        };
        primaryWanEntry =
          if networkingCfg.wan or null != null then
            [ (mkWanEntry "wan" networkingCfg.wan) ]
          else
            [ ];
        additionalWans = mapAttrsToList (
          name: wan: mkWanEntry name wan
        ) (networkingCfg.wans or { });
      in
      primaryWanEntry ++ additionalWans;

  routedInterfaceEntries =
    if !hasRouterNetworking then [ ]
    else
      mapAttrsToList (
        name: iface:
        let
          matchingSubnetIds = map (s: s.id) (
            filter (s: s.id == "routed:${name}") inventorySubnets
          );
        in
        {
          id = "routed:${name}";
          name = name;
          device = iface.device;
          kind =
            if iface.vlanId != null then "vlan"
            else "physical";
          role = iface.role;
          parentDevice = iface.parentDevice;
          vlanId = iface.vlanId;
          ipv4Address = iface.ipv4Address;
          ipv6Prefix = iface.ipv6Prefix;
          mtu = iface.mtu;
          subnetRefs = matchingSubnetIds;
          provenance = [
            (mkProvenance "router-networking" "services.router-networking.routedInterfaces.${name}")
          ];
        }
      ) routedInterfaces;

  vpnInterfaceEntries = map (
    vpn:
    {
      id = "vpn:${vpn.name}";
      name = vpn.name;
      device = vpn.interface;
      kind = "virtual";
      role = "vpn";
      parentDevice = null;
      vlanId = null;
      ipv4Address = null;
      ipv6Prefix = null;
      mtu = null;
      subnetRefs = [ ];
      provenance = [
        (mkProvenance "router-dashboard" "services.router-dashboard.vpnServices")
      ];
    }
  ) effectiveVpnServices;

  inventoryInterfaces = sortById (wanInterfaceEntries ++ routedInterfaceEntries ++ vpnInterfaceEntries);

  # --- Prefix-centric inventory entries ---

  inventoryPrefixes = sortById (map (
    subnet:
    {
      id = "prefix:${subnet.id}";
      cidr = subnet.cidr;
      label = subnet.label;
      interfaceRef =
        if strings.hasPrefix "routed:" subnet.id then
          subnet.id
        else if subnet.interface != null then
          let
            matches = filter (i:
              i.device == subnet.interface.device
              && i.role == subnet.interface.role
            ) inventoryInterfaces;
          in
          if matches != [ ] then (builtins.head matches).id else null
        else null;
      gatewayAddress = subnet.gatewayAddress;
      role = if subnet.interface != null then subnet.interface.role else null;
      dhcpBackend = subnet.dhcpBackend;
      hostCount = length (filter (h: h.subnetRef == subnet.id) inventoryHosts);
      dynamicPools = subnet.dynamicPools;
      provenance = subnet.provenance;
    }
  ) inventorySubnets);

  inventoryEdges =
    let
      segmentEdges = map (
        prefix:
        let
          subnetRef = strings.removePrefix "prefix:" prefix.id;
        in
        {
          id = "edge:segment:${subnetRef}";
          kind = "segment";
          label = "${prefix.label} segment";
          interfaceRef = prefix.interfaceRef;
          prefixRef = prefix.id;
          inherit subnetRef;
          destination = prefix.cidr;
          gatewayAddress = prefix.gatewayAddress;
          active = true;
          confidence = "declared";
          inference = "declared";
          provenance = prefix.provenance;
        }
      ) inventoryPrefixes;

      upstreamEdges = map (
        iface:
        {
          id = "edge:upstream:${iface.id}";
          kind = "upstream";
          label = "${iface.name} upstream";
          interfaceRef = iface.id;
          prefixRef = null;
          subnetRef = null;
          destination = "0.0.0.0/0";
          gatewayAddress = null;
          active = false;
          confidence = "declared";
          inference = "declared";
          provenance = iface.provenance;
        }
      ) (filter (iface: iface.role == "wan") inventoryInterfaces);

      overlayEdges = map (
        iface:
        {
          id = "edge:overlay:${iface.id}";
          kind = "overlay";
          label = "${iface.name} overlay";
          interfaceRef = iface.id;
          prefixRef = null;
          subnetRef = null;
          destination = null;
          gatewayAddress = null;
          active = null;
          confidence = "declared";
          inference = "declared";
          provenance = iface.provenance;
        }
      ) (filter (iface: iface.role == "vpn" || iface.kind == "virtual") inventoryInterfaces);
    in
    sortById (segmentEdges ++ upstreamEdges ++ overlayEdges);

  inventoryArtifact = pkgs.writeText "router-dashboard-inventory.json" (
    builtins.toJSON {
      schemaVersion = 3;
      authoritative = false;
      authoritySurface = "declarative-router-config";
      notes = [
        "This artifact is a read-only reduction of declarative router state."
        "Runtime lease and reconciliation overlays belong in separate dashboard surfaces."
      ];
      subnets = inventorySubnets;
      hosts = inventoryHosts;
      reservedAddresses = inventoryReservedAddresses;
      interfaces = inventoryInterfaces;
      prefixes = inventoryPrefixes;
      edges = inventoryEdges;
    }
  );

  # Interfaces whose counters make up the WAN throughput chart.
  # WHY: role-wan dashboard interfaces, when given, replace the
  # router-networking WANs rather than adding to them: a PPP or VLAN device
  # listed there carries the same bytes as the WAN device under it, and
  # summing both would double the throughput.
  dashboardWanDevices = map (iface: iface.device) (filter (iface: iface.role == "wan") effectiveInterfaces);
  chartWanDevices = unique (
    if dashboardWanDevices != [ ] then dashboardWanDevices
    else map (iface: iface.device) wanInterfaceEntries
  );

  # WHY: docs/router-dashboard.md#top-talkers. Hosts are counted on the
  # LAN side, by MAC, at netdev ingress/egress: those hooks run before the
  # flowtable fast path, which a forward-chain counter would miss.
  # GOTCHA: no "is it the router?" test. Hairpin masquerade makes forwarded
  # packets look router-bound, and netdev ingress runs before conntrack, so
  # traffic with the router itself counts for the host like any other.
  topTalkersCfg = cfg.topTalkers;
  topTalkersInterfaces =
    if topTalkersCfg.interfaces != [ ] then topTalkersCfg.interfaces
    else unique (map (iface: iface.device) (filter (iface: iface.role != "wan") routedInterfaceEntries));
  topTalkersRuleset = pkgs.writeText "router-dashboard-accounting.nft" ''
    table netdev ${topTalkersTable} {
      set up { type ether_addr; size ${toString topTalkersCfg.maxHosts}; flags dynamic,timeout; timeout 2h; counter; }
      set down { type ether_addr; size ${toString topTalkersCfg.maxHosts}; flags dynamic,timeout; timeout 2h; counter; }
      counter unattributed_up { }
      counter unattributed_down { }
      chain lan_ingress {
        type filter hook ingress devices = { @DEVICES@ } priority -500; policy accept;
        meta protocol != { ip, ip6 } return
        ether saddr & 01:00:00:00:00:00 == 01:00:00:00:00:00 return
        ether daddr & 01:00:00:00:00:00 == 01:00:00:00:00:00 return
        update @up { ether saddr } return
        counter name "unattributed_up"
      }
      chain lan_egress {
        type filter hook egress devices = { @DEVICES@ } priority -500; policy accept;
        meta protocol != { ip, ip6 } return
        ether daddr & 01:00:00:00:00:00 == 01:00:00:00:00:00 return
        update @down { ether daddr } return
        counter name "unattributed_down"
      }
    }
  '';
  # INVARIANT: the unit owns this table; stopping it (or turning the option
  # off) must take the per-packet lookups away, not leave them until reboot.
  topTalkersStopScript = pkgs.writeShellApplication {
    name = "router-dashboard-accounting-stop";
    runtimeInputs = [ pkgs.nftables ];
    text = ''
      # "add" first makes the delete a no-op when the table is already gone.
      printf '%s\n' 'add table netdev ${topTalkersTable}' 'delete table netdev ${topTalkersTable}' | nft -f -
    '';
  };
  topTalkersScript = pkgs.writeShellApplication {
    name = "router-dashboard-accounting";
    runtimeInputs = [ pkgs.nftables pkgs.coreutils pkgs.gnused ];
    text = ''
      # ACCOUNTING_INTERFACES comes from the unit: names never hold spaces.
      read -ra configured <<<"''${ACCOUNTING_INTERFACES:-}"
      present=()
      for iface in "''${configured[@]}"; do
        if [ -e "/sys/class/net/$iface" ]; then
          present+=("$iface")
        else
          echo "router-dashboard-accounting: skipping missing interface $iface" >&2
        fi
      done

      transaction="$(mktemp)"
      trap 'rm -f "$transaction"' EXIT
      # GOTCHA: "add" then "delete" makes the delete safe when the table is
      # absent; the whole file is one transaction, so there is no window
      # without accounting on a re-run (counters do restart from zero).
      printf '%s\n' 'add table netdev ${topTalkersTable}' 'delete table netdev ${topTalkersTable}' >"$transaction"
      if [ "''${#present[@]}" -eq 0 ]; then
        echo "router-dashboard-accounting: no LAN interface is present; accounting off" >&2
      else
        devices="$(printf '"%s", ' "''${present[@]}")"
        devices="''${devices%, }"
        sed "s|@DEVICES@|$devices|" ${topTalkersRuleset} >>"$transaction"
      fi
      nft -f "$transaction"
    '';
  };

  normalizeRole = role:
    if role == "management" then
      "mgmt"
    else
      role;

  effectiveInterfaces =
    if cfg.interfaces != [ ] || !cfg.autoInterfacesFromOptimizations then
      cfg.interfaces
    else
      mapAttrsToList (_name: iface: {
        device = iface.device;
        label = iface.label;
        role = normalizeRole iface.role;
      }) optimizationInterfaces;

  effectiveVpnServices =
    optionals
      (
        hasRouterOption [ "services" "router-wireguard" "enable" ]
        && (config.services.router-wireguard.enable or false)
      )
      [
        {
          kind = "wireguard";
          name = config.services.router-wireguard.interfaceName;
          systemdUnit = "wireguard-${config.services.router-wireguard.interfaceName}";
          interface = config.services.router-wireguard.interfaceName;
        }
      ]
    ++ optionals (hasRouterOption [ "services" "router-openvpn" "instances" ]) (
      mapAttrsToList
        (name: instance: {
          kind = "openvpn";
          name = name;
          systemdUnit = "openvpn-${name}";
          interface = instance.interfaceName;
        })
        (config.services.router-openvpn.instances or { })
    )
    ++ optionals
      (
        hasRouterOption [ "services" "router-tailscale" "enable" ]
        && (config.services.router-tailscale.enable or false)
      )
      [
        {
          kind = "tailscale";
          name = "tailscale";
          systemdUnit = "tailscaled";
          interface = config.services.router-tailscale.interfaceName;
        }
      ]
    ++ optionals
      (
        hasRouterOption [ "services" "router-headscale" "enable" ]
        && (config.services.router-headscale.enable or false)
      )
      [
        {
          kind = "headscale";
          name = "headscale";
          systemdUnit = "headscale";
          interface = null;
        }
      ]
    ++ optionals
      (
        hasRouterOption [ "services" "router-netbird" "enable" ]
        && (config.services.router-netbird.enable or false)
      )
      [
        {
          kind = "netbird";
          name = config.services.router-netbird.clientName;
          systemdUnit = "netbird-${config.services.router-netbird.clientName}";
          interface = config.services.router-netbird.interfaceName;
        }
      ]
    ++ optionals
      (
        hasRouterOption [ "services" "router-zerotier" "enable" ]
        && (config.services.router-zerotier.enable or false)
      )
      [
        {
          kind = "zerotier";
          name = "zerotier";
          systemdUnit = "zerotierone";
          interface = config.services.router-zerotier.interfaceName;
        }
      ];

  effectiveTunnels =
    optionals
      (
        hasRouterOption [ "services" "router-tunnels" "tunnels" ]
        && hasRouterOption [ "services" "router-tunnels" "enable" ]
        && (config.services.router-tunnels.enable or false)
      )
      (map (tunnel: {
        provider = tunnel.provider;
        name = tunnel.name;
        systemdUnit = tunnel.systemdUnit;
        publicUrl = tunnel.publicUrl;
        description = tunnel.description;
      }) (config.services.router-tunnels.tunnels or [ ]));

  effectiveRemoteAdmin =
    optionals
      (
        hasRouterOption [ "services" "router-remote-admin" "entries" ]
        && hasRouterOption [ "services" "router-remote-admin" "enable" ]
        && (config.services.router-remote-admin.enable or false)
      )
      (map (entry: {
        kind = entry.kind;
        name = entry.name;
        systemdUnit = entry.systemdUnit;
        url = entry.url;
        description = entry.description;
      }) (config.services.router-remote-admin.entries or [ ]));

  # Package all dashboard static files
  dashboardStatic = pkgs.stdenv.mkDerivation {
    name = "router-dashboard-static";
    src = ./router-dashboard;

    installPhase = ''
      mkdir -p $out
      cp -r * $out/

      # Generate config.js with Nix-provided configuration
      cat > $out/js/config.js << 'EOF'
      window.DASHBOARD_CONFIG = {
        interfaces: ${builtins.toJSON (map (iface: {
          device = iface.device;
          label = iface.label;
          role = iface.role;
        }) effectiveInterfaces)},
        links: ${builtins.toJSON (map (link: {
          label = link.label;
          kind = link.kind;
          url = link.url;
          copyText = link.copyText;
          icon = link.icon;
        }) cfg.links)},
        services: ${builtins.toJSON cfg.services},
        vpnServices: ${builtins.toJSON effectiveVpnServices},
        tunnels: ${builtins.toJSON effectiveTunnels},
        remoteAdmin: ${builtins.toJSON effectiveRemoteAdmin},
        wolDevices: ${builtins.toJSON (map (device: {
          name = device.name;
          macAddress = device.macAddress;
          broadcastAddress = device.broadcastAddress;
          port = device.port;
        }) cfg.wakeOnLan.devices)},
        topology: ${builtins.toJSON (cfg.topology.nodes != { })},
        nat64Enabled: ${builtins.toJSON (config.services.router-nat64.enable or false)},
        topTalkersEnabled: ${builtins.toJSON cfg.topTalkers.enable},
        refreshInterval: ${toString cfg.refreshInterval},
        theme: ${builtins.toJSON cfg.theme}
      };
      EOF

      # Inject theme into HTML
      ${pkgs.gnused}/bin/sed -i 's/<html lang="en">/<html lang="en" data-theme="${cfg.theme}">/' $out/index.html
    '';
  };

  # API server script
  apiServer = ./router-dashboard/api/server.py;
  fail2banSnapshotScript = ./router-dashboard/scripts/router-dashboard-fail2ban-snapshot.py;

in {
  options.services.router-dashboard = {
    enable = mkEnableOption "enhanced router web dashboard";

    port = mkOption {
      type = types.port;
      default = 8888;
      description = "Port for the router dashboard";
    };

    bind-address = mkOption {
      type = types.str;
      default = "0.0.0.0";
      description = "IP address to bind the dashboard to";
    };

    interfaces = mkOption {
      type = types.listOf (types.submodule {
        options = {
          device = mkOption {
            type = types.str;
            description = "Network interface device name (e.g., eth0, ens18)";
          };
          label = mkOption {
            type = types.str;
            description = "Human-readable label for the interface (e.g., WAN, LAN)";
          };
          role = mkOption {
            type = types.enum [ "wan" "lan" "opt" "mgmt" ];
            default = "opt";
            description = "Interface role: wan (external), lan (internal), opt (optional), mgmt (management)";
          };
        };
      });
      default = [];
      example = [
        { device = "ens17"; label = "WAN"; role = "wan"; }
        { device = "ens16"; label = "LAN"; role = "lan"; }
        { device = "ens18"; label = "Management"; role = "mgmt"; }
      ];
      description = "Network interfaces to monitor with labels";
    };

    autoInterfacesFromOptimizations = mkOption {
      type = types.bool;
      default = true;
      description = ''
        When true, derive dashboard interfaces from
        services.router-optimizations.interfaces if no explicit interface list
        is set here.
      '';
    };

    links = mkOption {
      type = types.listOf (types.submodule {
        options = {
          label = mkOption {
            type = types.str;
            description = "Link button label";
          };
          kind = mkOption {
            type = types.enum [ "link" "copy" ];
            default = "link";
            description = "Whether the quick link opens a URL or copies text to the clipboard.";
          };
          url = mkOption {
            type = types.str;
            default = "";
            description = "URL to link to";
          };
          copyText = mkOption {
            type = types.str;
            default = "";
            description = "Text copied to the clipboard when kind = copy.";
          };
          icon = mkOption {
            type = types.str;
            default = "";
            description = "Optional emoji icon";
          };
        };
      });
      default = [
        { label = "DNS Admin"; url = "http://gateway:5380"; icon = "🌍"; }
      ];
      description = "Quick links to display on dashboard";
    };

    services = mkOption {
      type = types.listOf types.str;
      default = [
        "nftables"
        "caddy"
        "prometheus"
        "grafana"
        "netdata"
      ];
      description = "Systemd services to monitor";
    };

    mutationAuth.tokenFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/run/agenix/router-dashboard-mutation-token";
      description = ''
        Runtime file containing the shared bearer token required for dashboard
        mutation endpoints. Keep this outside the Nix store, for example via
        agenix, because the token is read at runtime by the dashboard service.
      '';
    };

    serviceControl.services = mkOption {
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.str;
            description = "Dashboard-monitored service name to expose as restart-capable.";
          };
          unit = mkOption {
            type = types.str;
            default = "";
            description = "Systemd unit to restart. If omitted, the service name is used.";
          };
        };
      });
      default = [ ];
      apply = map (entry: entry // { unit = if entry.unit == "" then entry.name else entry.unit; });
      example = [
        {
          name = "caddy";
          unit = "caddy.service";
        }
      ];
      description = ''
        Explicit allowlist of dashboard services that may be restarted through
        the authenticated service-control API. The first supported action set is
        intentionally narrow: restart only.
      '';
    };

    refreshInterval = mkOption {
      type = types.int;
      default = 5;
      description = "Widget refresh interval in seconds";
    };

    theme = mkOption {
      type = types.enum [ "dark" "light" ];
      default = "dark";
      description = "Dashboard color theme";
    };

    wakeOnLan.devices = mkOption {
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.str;
            description = "Display name for the Wake-on-LAN target.";
          };
          macAddress = mkOption {
            type = types.str;
            description = "Target MAC address in AA:BB:CC:DD:EE:FF format.";
          };
          broadcastAddress = mkOption {
            type = types.str;
            default = "255.255.255.255";
            description = "Broadcast address used for the magic packet.";
          };
          port = mkOption {
            type = types.port;
            default = 9;
            description = "UDP port used for Wake-on-LAN magic packets.";
          };
        };
      });
      default = [];
      example = [
        {
          name = "Media Server";
          macAddress = "AA:BB:CC:DD:EE:FF";
          broadcastAddress = "10.10.10.255";
          port = 9;
        }
      ];
      description = "Devices exposed in the dashboard Wake-on-LAN widget.";
    };

    gatewayHealth.targets = mkOption {
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.str;
            description = "Label shown in the gateway-health widget.";
          };
          host = mkOption {
            # SECURITY: passed to ping as an argument; the pattern rules out a leading '-' and whitespace.
            type = types.strMatching "[A-Za-z0-9:][A-Za-z0-9.:_-]*";
            description = "IP address or hostname to ping.";
          };
        };
      });
      default = [
        { name = "Cloudflare"; host = "1.1.1.1"; }
        { name = "Google"; host = "8.8.8.8"; }
      ];
      example = [
        { name = "ISP DNS"; host = "203.0.113.53"; }
        { name = "Quad9"; host = "9.9.9.9"; }
      ];
      description = ''
        External hosts pinged by the gateway-health widget. The default
        gateway is always pinged first as "Gateway" and is not part of this
        list. Names must be unique and must not be "Gateway". An empty list
        pings only the gateway.
      '';
    };

    prometheusUrl = mkOption {
      type = types.nullOr types.str;
      default = derivedPrometheusUrl;
      defaultText = literalMD ''
        `http://127.0.0.1:<port>` (plus the `webExternalUrl` path) when
        `services.prometheus` runs on this host, otherwise `null`.
      '';
      example = "http://10.10.10.1:9090";
      description = ''
        Prometheus base URL for the Overview health strip: client trend,
        alerts in the last 24 hours and 30-day availability. `null` leaves
        those figures out; the overall state still works without them.
      '';
    };

    clients.hiddenMacAddresses = mkOption {
      type = types.listOf (types.strMatching "([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}");
      default = [ ];
      example = [ "aa:bb:cc:dd:ee:01" ];
      description = ''
        MAC addresses of infrastructure (switches, access points, the HA
        peer) that the Clients page hides unless "router & infrastructure"
        is ticked. The router's own interface MACs are always hidden that way.
      '';
    };

    topology = {
      observer = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "router";
        description = ''
          Node that stands for this router. Everything on the map is judged
          from here: a device behind a failed one is shown as cut off.
          Required when `topology.nodes` is not empty.
        '';
      };

      nodes = mkOption {
        default = { };
        description = ''
          Devices on the Network map, and the cable each one hangs from.
          The map is hidden while this is empty.
        '';
        example = literalExpression ''
          {
            router = { kind = "router"; };
            core = {
              kind = "switch";
              address = "10.0.10.2";
              uplink = { node = "router"; ownPort = { name = "gi1"; ifIndex = 1; }; };
            };
            desk-switch = {
              kind = "switch";
              managed = false;
              uplink = { node = "core"; parentPort = { name = "gi7"; ifIndex = 7; }; };
            };
          }
        '';
        type = types.attrsOf (types.submodule {
          options = {
            label = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Name on the map; the attribute name when null.";
            };
            kind = mkOption {
              type = types.enum [ "internet" "modem" "router" "switch" "ap" "server" "vm" "storage" "device" ];
              default = "device";
              description = "Device class shown on the map.";
            };
            address = mkOption {
              type = types.nullOr (types.strMatching "[0-9A-Fa-f.:]+");
              default = null;
              description = ''
                IP address to ping. It is also the Prometheus `instance` label
                under which this device's SNMP port metrics are looked up.
              '';
            };
            macAddress = mkOption {
              type = types.nullOr (types.strMatching "([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}");
              default = null;
              description = ''
                MAC address, to find a DHCP device that is not at `address`,
                for example before it picks up a new reservation.
              '';
            };
            managed = mkOption {
              type = types.bool;
              default = true;
              description = ''
                Set to false for a switch or converter without an address. Its
                state is then inferred from its cable and what is behind it.
              '';
            };
            confirmed = mkOption {
              type = types.bool;
              default = true;
              description = "Set to false to mark this device's wiring as a guess on the map.";
            };
            note = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Extra text in the device's details.";
            };
            uplink = mkOption {
              default = null;
              description = "Cable towards the internet; null for the top of the map.";
              type = types.nullOr (types.submodule {
                options = {
                  node = mkOption {
                    type = types.str;
                    description = "Name of the node at the other end.";
                  };
                  parentPort = mkTopologyPort "Port on the uplink node.";
                  ownPort = mkTopologyPort "Port on this node.";
                };
              });
            };
          };
        });
      };

      extraLinks = mkOption {
        default = [ ];
        description = "Cables beside the uplinks, such as a second WAN leg or an HA sync cable.";
        type = types.listOf (types.submodule {
          options = {
            a = mkOption { type = types.str; description = "Node at one end."; };
            b = mkOption { type = types.str; description = "Node at the other end."; };
            aPort = mkTopologyPort "Port on node `a`.";
            bPort = mkTopologyPort "Port on node `b`.";
            label = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Text on the link.";
            };
          };
        });
      };
    };

    topTalkers = {
      enable = mkEnableOption ''
        per-host traffic accounting for the Top Talkers card. Every packet on
        the LAN interfaces takes one extra nftables set lookup, which also
        runs for flows the flowtable fast path offloads'';

      interfaces = mkOption {
        type = types.listOf (types.strMatching "[A-Za-z0-9_.:@-]+");
        default = [ ];
        example = [ "br-lan" "vlan20" ];
        description = ''
          LAN-side interfaces to count hosts on. Empty means every
          `services.router-networking.routedInterfaces` device that is not a
          WAN. Hosts are counted by MAC address as seen on these interfaces,
          so a host behind another router counts as that router.
        '';
      };

      maxHosts = mkOption {
        type = types.ints.between 16 65536;
        default = 512;
        description = ''
          Most hosts counted per direction. Traffic of hosts beyond this, and
          of hosts idle for over two hours that come back while the table is
          full, is counted as unattributed rather than per host.
        '';
      };
    };

    attention = {
      diskPaths = mkOption {
        type = types.listOf types.str;
        default = [ "/" "/var" "/nix" ];
        example = [ "/" "/var/lib" ];
        description = ''
          Paths whose filesystem gets a banner when it is fuller than
          `diskThresholdPercent`. Paths on one filesystem are reported once;
          a missing path is skipped.
        '';
      };

      diskThresholdPercent = mkOption {
        type = types.ints.between 50 99;
        default = 90;
        description = "Used-space percentage (as `df` counts it) at which a disk banner appears.";
      };

      certificateFiles = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "/var/lib/acme/router.example.net/cert.pem" ];
        description = ''
          PEM certificate files to warn about before they expire. The
          dashboard user must be able to read them; an unreadable file gets
          its own banner.
        '';
      };

      certificateWarningDays = mkOption {
        type = types.ints.positive;
        default = 14;
        description = "Days before a certificate's expiry at which its banner appears.";
      };
    };

    cloudflareTokenFile = mkOption {
      type = types.nullOr types.str;
      default =
        if config ? age && config.age ? secrets && config.age.secrets ? cloudflare-api-key then
          config.age.secrets.cloudflare-api-key.path
        else
          null;
      description = "Path to optional Cloudflare API token file for Caddy DNS validation.";
    };
  };

  config = mkMerge [
    (mkIf cfg.enable {
      users.users.router-dashboard = {
        isSystemUser = true;
        group = "router-dashboard";
        description = "Router dashboard service user";
        extraGroups = [ "systemd-journal" ];
      };

      users.groups.router-dashboard = { };

      systemd.services.router-dashboard-accounting = mkIf topTalkersCfg.enable {
        description = "Per-host LAN traffic accounting for the router dashboard";
        # WHY: like router-firewall-flowtable, attach after the interfaces
        # exist; a netdev chain naming a missing device fails to load.
        after = [ "network-online.target" "nftables.service" ];
        wants = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];
        # GOTCHA: nftables reload/restart flushes the whole ruleset, this
        # table included; follow it so the table comes back.
        partOf = [ "nftables.service" ];
        unitConfig.ReloadPropagatedFrom = [ "nftables.service" ];
        environment.ACCOUNTING_INTERFACES = concatStringsSep " " topTalkersInterfaces;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = getExe topTalkersScript;
          ExecReload = getExe topTalkersScript;
          ExecStop = getExe topTalkersStopScript;
        };
      };

      # Router dashboard service
      systemd.services.router-dashboard = {
        description = "Enhanced Router Dashboard HTTP Server";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];

        environment = {
          DASHBOARD_PORT = toString cfg.port;
          DASHBOARD_BIND = cfg.bind-address;
          DASHBOARD_STATIC = "${dashboardStatic}";
          DASHBOARD_THEME = cfg.theme;
          DASHBOARD_INTERFACES = builtins.toJSON (map (iface: {
            device = iface.device;
            label = iface.label;
            role = iface.role;
          }) effectiveInterfaces);
          DASHBOARD_SERVICES = builtins.toJSON monitoredServiceNames;
          DASHBOARD_MUTATION_AUTH_TOKEN_FILE = if dashboardMutationAuthTokenFile == null then "" else dashboardMutationAuthTokenFile;
          DASHBOARD_SYSTEMCTL_PATH = "${pkgs.systemd}/bin/systemctl";
          DASHBOARD_SERVICE_CONTROL_SERVICES = builtins.toJSON normalizedServiceControlServices;
          DASHBOARD_VPNS = builtins.toJSON effectiveVpnServices;
          DASHBOARD_TUNNELS = builtins.toJSON effectiveTunnels;
          DASHBOARD_REMOTE_ADMIN = builtins.toJSON effectiveRemoteAdmin;
          DASHBOARD_WOL_DEVICES = builtins.toJSON cfg.wakeOnLan.devices;
          DASHBOARD_GATEWAY_HEALTH_TARGETS = builtins.toJSON cfg.gatewayHealth.targets;
          DASHBOARD_INVENTORY_FILE = "${inventoryArtifact}";
          DASHBOARD_INVENTORY_ENABLED = "1";
          DASHBOARD_NAT64_PREFIX = if config.services.router-nat64.enable or false then config.services.router-nat64.ipv6Prefix else "";
          DASHBOARD_NAT64_POOL = if config.services.router-nat64.enable or false then config.services.router-nat64.ipv4Pool else "";
          DASHBOARD_CLAT_STATUS_FILE = if config.services.router-clat.enable or false then "/run/router-clat/status.json" else "";
          DASHBOARD_FAIL2BAN_STATUS_FILE = fail2banSnapshotFile;
          DASHBOARD_KEA_LEASES_FILE = keaLeaseSnapshotFile;
          DASHBOARD_PROMETHEUS_URL = if cfg.prometheusUrl == null then "" else cfg.prometheusUrl;
          # WHY: chart rate() windows must hold at least two scrapes.
          DASHBOARD_PROMETHEUS_SCRAPE_INTERVAL =
            let interval = prometheusCfg.globalConfig.scrape_interval or null;
            in if interval == null then "1m" else interval;
          DASHBOARD_WAN_DEVICES = builtins.toJSON chartWanDevices;
          # WHY: vendor names come from the nixpkgs OUI list, never fetched at runtime.
          DASHBOARD_OUI_FILE = "${pkgs.hwdata}/share/hwdata/oui.txt";
          DASHBOARD_CLIENTS_STATE_FILE = clientsSeenStateFile;
          DASHBOARD_CLIENTS_HIDDEN_MACS = builtins.toJSON cfg.clients.hiddenMacAddresses;
          DASHBOARD_TOPOLOGY = builtins.toJSON cfg.topology;
          # WHY: router-dhcp runs networkd's own DHCP server, whose leases are
          # only reachable through networkctl (its varlink Describe call).
          DASHBOARD_NETWORKD_DHCP = if routerDhcpCfg != null && (routerDhcpCfg.enable or false) then "1" else "0";
          DASHBOARD_TOP_TALKERS = if topTalkersCfg.enable then "1" else "0";
          DASHBOARD_TOP_TALKERS_TABLE = topTalkersTable;
          DASHBOARD_TOP_TALKERS_STATE_FILE = topTalkersStateFile;
          # WHY: with router-ha, VRRP transitions come from its structured
          # events (with the reason); keepalived's own lines are the fallback.
          DASHBOARD_ATTENTION_DISK_PATHS = builtins.toJSON cfg.attention.diskPaths;
          DASHBOARD_ATTENTION_DISK_THRESHOLD = toString cfg.attention.diskThresholdPercent;
          DASHBOARD_ATTENTION_CERT_FILES = builtins.toJSON cfg.attention.certificateFiles;
          DASHBOARD_ATTENTION_CERT_DAYS = toString cfg.attention.certificateWarningDays;
          DASHBOARD_HA_EVENTS = if config.services.router-ha.enable or false then "1" else "0";
          DASHBOARD_CLOUDFLARE_TOKEN_FILE = if cfg.cloudflareTokenFile != null then cfg.cloudflareTokenFile else "";
          TECHNITIUM_URL = "http://localhost:5380";
          TECHNITIUM_RUNTIME_API_KEY_FILE =
            if config.services.router-technitium.enable or false then technitiumTokenSnapshotFile else "";
          TECHNITIUM_API_KEY_FILE =
            let
              # WHY: without router-technitium, keep the historical
              # technitium-api-key age secret as the fallback.
              tokenFile =
                if config.services ? router-technitium then
                  config.services.router-technitium.resolvedApiKeyFile
                else if (config.age.secrets or { }) ? technitium-api-key then
                  config.age.secrets.technitium-api-key.path
                else
                  null;
            in
            if tokenFile != null then tokenFile else "";
        };

        serviceConfig = {
          Type = "simple";
          ExecStart = "${pkgs.python3}/bin/python3 ${apiServer}";
          Restart = "always";
          RestartSec = "5s";

          User = "router-dashboard";
          Group = "router-dashboard";
          # Holds clients-seen.json (first/last seen per MAC).
          StateDirectory = "router-dashboard";
          StateDirectoryMode = "0750";

          # Security hardening
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          ProtectKernelTunables = true;
          ProtectControlGroups = true;
          # PrivateUsers omitted: conflicts with AmbientCapabilities on non-root users.
          # The dedicated service user + CapabilityBoundingSet already provide isolation.

          # Network capabilities: CAP_NET_ADMIN for interface stats, CAP_NET_RAW for ping.
          # CAP_SETUID/CAP_SETGID are needed for the narrowly-scoped sudo path used
          # to query fail2ban-client status.
          AmbientCapabilities = [ "CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_SETUID" "CAP_SETGID" ];
          CapabilityBoundingSet = [ "CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_SETUID" "CAP_SETGID" ];

          # Read-only paths we need access to
          ReadOnlyPaths = [
            "/proc"
            "/sys/class/net"
            "/var/log/journal"
            # WHY: hosts that install secrets another way (sops-nix, clan
            # vars) have no /run/agenix; "-" keeps the unit starting there.
            "-/run/agenix"
            "/run/router-dashboard"
          ]
          ++ lib.optional (config.services.router-clat.enable or false) "/run/router-clat"
          # WHY: "-" so a certificate not issued yet gets an "unreadable"
          # banner instead of stopping the dashboard from starting.
          ++ map (path: "-${path}") cfg.attention.certificateFiles
          ++ lib.optional (dashboardMutationAuthTokenFile != null) dashboardMutationAuthTokenFile
          ++ lib.optional (cfg.cloudflareTokenFile != null) cfg.cloudflareTokenFile;
        };

        path = with pkgs; [
          iproute2
          procps
          conntrack-tools
          nftables
          coreutils
          systemd
          iputils # for ping
          openssl # certificate expiry for the attention banners
          fail2ban
          speedtest-cli # for speed tests
          wireguard-tools # for WireGuard peer status
          "/run/wrappers" # for sudo wrapper
        ];
      };

      # Allow the dashboard service user to run fail2ban-client status (read-only) without password
      security.sudo.extraConfig = ''
        router-dashboard ALL=(ALL) NOPASSWD: ${pkgs.fail2ban}/bin/fail2ban-client status
        router-dashboard ALL=(ALL) NOPASSWD: ${pkgs.fail2ban}/bin/fail2ban-client status *
      '' + concatMapStrings (entry:
        let
          unit = entry.unit;
        in
        ''
          router-dashboard ALL=(root) NOPASSWD: ${pkgs.systemd}/bin/systemctl restart ${unit}
        ''
      ) normalizedServiceControlServices;

      # Allow dashboard port in NixOS firewall when it is active.
      # NOTE: when router-firewall is enabled instead, add the dashboard port via:
      #   services.router-firewall.trustedTcpPorts = [ cfg.port ];
      networking.firewall.allowedTCPPorts = mkIf config.networking.firewall.enable [ cfg.port ];

      systemd.tmpfiles.rules = [
        "d /run/router-dashboard 0750 root router-dashboard -"
      ];

      systemd.services.router-dashboard-fail2ban-snapshot = mkIf (config.services.fail2ban.enable or false) {
        description = "Refresh router dashboard fail2ban status snapshot";
        after = [ "fail2ban.service" ];
        requires = [ "fail2ban.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.python3}/bin/python3 ${fail2banSnapshotScript}";
          User = "root";
          Group = "root";
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          ReadWritePaths = [ "/run/router-dashboard" ];
          ProtectClock = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          RestrictNamespaces = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
        };
        environment = {
          DASHBOARD_FAIL2BAN_CLIENT = "${pkgs.fail2ban}/bin/fail2ban-client";
          DASHBOARD_FAIL2BAN_STATUS_FILE = fail2banSnapshotFile;
          DASHBOARD_FAIL2BAN_STATUS_GROUP = "router-dashboard";
        };
        wantedBy = [ "multi-user.target" ];
      };

      systemd.timers.router-dashboard-fail2ban-snapshot = mkIf (config.services.fail2ban.enable or false) {
        description = "Refresh router dashboard fail2ban status snapshot periodically";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "30s";
          OnUnitActiveSec = "30s";
          Unit = "router-dashboard-fail2ban-snapshot.service";
        };
      };

      systemd.services.router-dashboard-kea-lease-snapshot = mkIf (
        (config.services.router-kea.enable or false) || (config.services.kea.dhcp4.enable or false)
      ) {
        description = "Refresh router dashboard Kea lease snapshot";
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          Group = "root";
          UMask = "0027";
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          ReadWritePaths = [ "/run/router-dashboard" ];
          ProtectClock = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          RestrictNamespaces = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
        };
        enableStrictShellChecks = true;
        script = ''
          set -euo pipefail
          tmp="$(${pkgs.coreutils}/bin/mktemp /run/router-dashboard/kea-dhcp4.leases.XXXXXX)"
          trap 'rm -f "$tmp"' EXIT

          header=""
          found_source=0

          for candidate in \
            /var/lib/private/kea/dhcp4.leases.2 \
            /var/lib/private/kea/dhcp4.leases \
            /var/lib/kea/dhcp4.leases.2 \
            /var/lib/kea/dhcp4.leases
          do
            if [ ! -f "$candidate" ]; then
              continue
            fi

            found_source=1

            if [ -z "$header" ]; then
              header="$(${pkgs.coreutils}/bin/head -n 1 "$candidate" || true)"
              if [ -n "$header" ]; then
                printf '%s\n' "$header" > "$tmp"
              fi
            fi

            ${pkgs.coreutils}/bin/tail -n +2 "$candidate" | ${pkgs.gnused}/bin/sed '/^$/d;/^#/d' >> "$tmp"
          done

          if [ "$found_source" -eq 0 ] || [ -z "$header" ]; then
            exit 0
          fi

          ${pkgs.coreutils}/bin/install -m 0640 -o root -g router-dashboard "$tmp" "${keaLeaseSnapshotFile}"
        '';
        wantedBy = [ "multi-user.target" ];
      };

      systemd.timers.router-dashboard-kea-lease-snapshot = mkIf (
        (config.services.router-kea.enable or false) || (config.services.kea.dhcp4.enable or false)
      ) {
        description = "Refresh router dashboard Kea lease snapshot periodically";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "30s";
          OnUnitActiveSec = "30s";
          Unit = "router-dashboard-kea-lease-snapshot.service";
        };
      };

      systemd.services.router-dashboard-technitium-token = mkIf (config.services.router-technitium.enable or false) {
        description = "Publish Technitium automation token for the router dashboard";
        after = [ "technitium-dns-server.service" ]
          ++ lib.optional (config.systemd.services ? technitium-bootstrap-api-token) "technitium-bootstrap-api-token.service";
        wants = lib.optional (config.systemd.services ? technitium-bootstrap-api-token) "technitium-bootstrap-api-token.service";
        before = [ "router-dashboard.service" ];
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          Group = "root";
          UMask = "0077";
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateNetwork = true;
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          ReadWritePaths = [ "/run/router-dashboard" ];
          ProtectClock = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          RestrictNamespaces = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
        };
        enableStrictShellChecks = true;
        script = ''
          set -euo pipefail
          src=${lib.escapeShellArg technitiumRuntimeApiTokenPath}
          dst=${lib.escapeShellArg technitiumTokenSnapshotFile}

          if [ ! -s "$src" ]; then
            # No runtime token (yet); leave any previous copy alone so the
            # dashboard can still fall back to TECHNITIUM_API_KEY_FILE.
            exit 0
          fi

          if [ -f "$dst" ] && ${pkgs.diffutils}/bin/cmp -s "$src" "$dst"; then
            exit 0
          fi

          ${pkgs.coreutils}/bin/install -m 0640 -o root -g router-dashboard "$src" "$dst"
        '';
        wantedBy = [ "multi-user.target" ];
      };

      systemd.timers.router-dashboard-technitium-token = mkIf (config.services.router-technitium.enable or false) {
        description = "Refresh the router dashboard copy of the Technitium automation token";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "5min";
          Unit = "router-dashboard-technitium-token.service";
        };
      };
    })

    # Auto-open dashboard port in router-firewall when both are enabled
    (optionalAttrs (
      hasRouterOption [ "services" "router-firewall" "enable" ]
      && hasRouterOption [ "services" "router-firewall" "trustedTcpPorts" ]
    ) (
      mkIf (cfg.enable && (config.services.router-firewall.enable or false)) {
        services.router-firewall.trustedTcpPorts = [ cfg.port ];
      }
    ))

    {
      assertions = [
        {
          # INVARIANT: the gateway widget keys latency history by name; "Gateway" is the built-in probe.
          assertion =
            let names = map (t: t.name) cfg.gatewayHealth.targets;
            in !(builtins.elem "Gateway" names) && lib.unique names == names;
          message = "router-dashboard gatewayHealth.targets names must be unique and must not be \"Gateway\".";
        }
        {
          assertion = cfg.serviceControl.services == [ ] || dashboardMutationAuthTokenFile != null;
          message = "router-dashboard service control requires services.router-dashboard.mutationAuth.tokenFile.";
        }
        {
          assertion = all (entry: builtins.elem entry.name monitoredServiceNames) normalizedServiceControlServices;
          message = "router-dashboard service-control services must also be present in the monitored dashboard service list.";
        }
        {
          assertion = topologyNodes == { } || (cfg.topology.observer != null && topologyNodes ? ${cfg.topology.observer});
          message = "router-dashboard topology.observer must name the topology node that is this router.";
        }
        {
          assertion =
            let
              uplinks = map (node: node.uplink.node) (filter (node: node.uplink != null) (attrValues topologyNodes));
              ends = concatMap (link: [ link.a link.b ]) cfg.topology.extraLinks;
            in
            all (name: topologyNodes ? ${name}) (uplinks ++ ends);
          message = "router-dashboard topology uplinks and extraLinks must name declared topology nodes.";
        }
        {
          assertion = !topologyHasCycle;
          message = "router-dashboard topology uplinks must not form a loop; put the redundant cable in topology.extraLinks.";
        }
      ];
    }
  ];
}
