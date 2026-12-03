{ config, options, lib, ... }:

# Cold standby (router-4gf): a router that holds no WAN and runs no
# exclusive router service until an operator promotes it, for example by
# activating a specialisation without this module enabled. For automatic
# failover use services.router-ha instead.
# WHY: docs/router-standby.md
with lib;

let
  cfg = config.services.router-standby;
  hasOption = path: hasAttrByPath path options;
  enabled = path: hasOption (path ++ [ "enable" ]) && attrByPath (path ++ [ "enable" ]) false config;

  # Typed services that would answer clients, claim the WAN or announce the
  # router; on a standby they compete with the primary.
  exclusiveServices = {
    "services.router-ha" = [ "services" "router-ha" ];
    "services.router-kea" = [ "services" "router-kea" ];
    "services.router-dhcp" = [ "services" "router-dhcp" ];
    "services.router-ddns" = [ "services" "router-ddns" ];
    "services.router-upnp" = [ "services" "router-upnp" ];
    "services.router-pppoe" = [ "services" "router-pppoe" ];
    "services.router-mdns" = [ "services" "router-mdns" ];
    "services.kea.dhcp4" = [ "services" "kea" "dhcp4" ];
    "services.kea.dhcp6" = [ "services" "kea" "dhcp6" ];
    "services.kea.dhcp-ddns" = [ "services" "kea" "dhcp-ddns" ];
  };
  activeExclusive = attrNames (filterAttrs (_: enabled) exclusiveServices);

  networks = config.systemd.network.networks;
  # GOTCHA: networkd accepts strings ("yes", "no", "ipv4") as well as booleans;
  # same truthiness as router-ha's RA detection.
  isTrue = v: v == true || builtins.elem v [ "yes" "true" "on" "1" "ipv4" "ipv6" ];
  # Networks that hand out addresses or prefixes, or advertise a router.
  announcing = attrNames (
    filterAttrs (
      name: network:
      !(elem name cfg.wanNetworks)
      && (
        isTrue (network.networkConfig.IPv6SendRA or false)
        || isTrue (network.networkConfig.DHCPServer or false)
        || isTrue (network.networkConfig.DHCPPrefixDelegation or false)
      )
    ) networks
  );
  undefinedWanNetworks = filter (name: (networks.${name}.matchConfig or { }) == { }) cfg.wanNetworks;

  unitTypes = [ "service" "socket" "timer" "path" ];
  unitsOf = type: map (removeSuffix ".${type}") (filter (hasSuffix ".${type}") cfg.units);
  unitDefined = {
    service = u: u.script != "" || u.serviceConfig ? ExecStart;
    socket = u: u.listenStreams != [ ] || u.listenDatagrams != [ ] || u.socketConfig != { };
    timer = u: u.timerConfig != { };
    path = u: u.pathConfig != { };
  };
  undefinedUnits = concatMap (
    type: map (n: "${n}.${type}") (filter (n: !(unitDefined.${type} config.systemd."${type}s".${n})) (unitsOf type))
  ) unitTypes;

  defaultWanNetworks =
    if hasOption [ "services" "router-networking" "networkNames" ] && config.services.router-networking.enable then
      attrValues config.services.router-networking.networkNames.wan
    else
      [ ];
in
{
  options.services.router-standby = {
    enable = mkEnableOption ''
      cold-standby guards: the WAN stays down and exclusive router services
      stay off until an operator promotes this router (for example with a
      specialisation that leaves this option off). Evaluation fails if this
      configuration would still answer clients or claim the WAN'';

    wanNetworks = mkOption {
      type = types.listOf types.str;
      default = defaultWanNetworks;
      defaultText = literalExpression "attrValues config.services.router-networking.networkNames.wan";
      example = [ "10-router-wan-primary" ];
      description = ''
        `systemd.network.networks` attributes of the WAN links. Each is held
        down (`ActivationPolicy=always-down`) with no DHCP client and no
        router advertisements accepted, so the standby never asks the modem
        for the lease the primary holds.
      '';
    };

    units = mkOption {
      type = types.listOf (types.strMatching ".+\\.(service|socket|timer|path)");
      default = [ ];
      example = [ "pangolin.service" "gerbil.service" ];
      description = ''
        Further units that must not run on the standby: they are removed
        from boot (`wantedBy` and `requiredBy`). Each must be defined by
        another module. The typed services that would compete with the
        primary (Kea, DHCP, DDNS, UPnP, PPPoE, mDNS, router-ha) are checked
        by assertions instead.
      '';
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      systemd.network.networks = genAttrs cfg.wanNetworks (_: {
        # INVARIANT: the modem can hand its single lease to whichever router
        # asks; networkd must keep the standby's WAN link down.
        linkConfig.ActivationPolicy = mkForce "always-down";
        networkConfig.DHCP = mkForce "no";
        networkConfig.IPv6AcceptRA = mkForce false;
      });
    }
    {
      # Keyed by the option's list, never by systemd's unit names (recursion).
      systemd = genAttrs (map (type: "${type}s") unitTypes) (
        types': genAttrs (unitsOf (removeSuffix "s" types')) (_: {
          wantedBy = mkForce [ ];
          requiredBy = mkForce [ ];
        })
      );
    }
    {
    assertions = [
      {
        assertion = cfg.wanNetworks != [ ];
        message = "services.router-standby needs at least one WAN in wanNetworks (none came from services.router-networking).";
      }
      {
        # GOTCHA: the guard alone would create a network that matches nothing.
        assertion = undefinedWanNetworks == [ ];
        message = "services.router-standby.wanNetworks names networks with no matchConfig: ${concatStringsSep ", " undefinedWanNetworks}.";
      }
      {
        assertion = activeExclusive == [ ];
        message = "services.router-standby: a cold standby must not enable ${concatStringsSep ", " activeExclusive}; they would compete with the primary.";
      }
      {
        assertion = announcing == [ ];
        message = "services.router-standby: networks ${concatStringsSep ", " announcing} send RAs, serve DHCP or request prefix delegation; a cold standby must not.";
      }
      {
        assertion = !config.networking.useDHCP;
        message = "services.router-standby: networking.useDHCP would start a DHCP client on the WAN; use systemd-networkd networks.";
      }
      {
        assertion = undefinedUnits == [ ];
        message = "services.router-standby.units names units no module defines: ${concatStringsSep ", " undefinedUnits}.";
      }
    ];
    }
  ]);
}
