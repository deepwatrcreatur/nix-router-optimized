{
  self,
  lib,
  pkgs,
  nixpkgs,
  system,
}:

let
  eval = import ./nixos-eval.nix {
    inherit lib pkgs nixpkgs system;
  };

  exportedModuleNames = builtins.attrNames self.nixosModules;

  routerMonitoringConsumerRules = builtins.toJSON {
    groups = [
      {
        name = "consumer";
        rules = [ { alert = "ConsumerAlert"; expr = "vector(1)"; } ];
      }
    ];
  };
  routerMonitoringRulesCfg = (nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      self.nixosModules.monitoring
      {
        router.monitoring = {
          enable = true;
          alerting.enable = true;
        };
        services.prometheus.rules = [ routerMonitoringConsumerRules ];
      }
    ];
  }).config.services.prometheus;

  vpnSmokeChecks = import ./vpn-smoke.nix {
    inherit self lib eval;
  };

  proFeaturesSmokeChecks = import ./pro-features-smoke.nix {
    inherit self lib eval;
  };

  interfaceFirewallInvariantChecks = import ./interface-firewall-invariants.nix {
    inherit self lib eval;
  };

  docExampleChecks = import ./doc-examples.nix {
    inherit
      self
      lib
      pkgs
      nixpkgs
      system
      ;
  };

  nptv6Checks = import ./router-nptv6.nix {
    inherit self lib eval;
  };

  pvdChecks = import ./router-pvd.nix {
    inherit self lib eval;
  };

  routerIpv6RaControlChecks = import ./router-ipv6-ra-control.nix {
    inherit self lib eval;
  };

  keaChecks = import ./router-kea-eval.nix {
    inherit self eval;
  };

  routerSecurityHardeningChecks = import ./router-security-hardened.nix {
    inherit self lib eval;
  };

  routerZonesChecks = import ./router-zones.nix {
    inherit self lib eval;
  };

  routerDashboardInventoryChecks = import ./router-dashboard-inventory.nix {
    inherit self eval lib pkgs;
  };

  routerDashboardHealthChecks = import ./router-dashboard-health.nix {
    inherit self eval lib pkgs;
  };

  routerDashboardTopTalkersChecks = import ./router-dashboard-top-talkers.nix {
    inherit self eval lib pkgs;
  };

  routerDashboardAttentionChecks = import ./router-dashboard-attention.nix {
    inherit self eval lib pkgs;
  };

  routerSecretFileChecks = import ./router-secret-files.nix {
    inherit self lib eval;
  };

  routerDashboardFirewallChecks = import ./router-dashboard-firewall.nix {
    inherit self eval lib;
  };

  routerObservabilityChecks = import ./router-observability.nix {
    inherit self lib eval;
  };

  dnsZoneSshChecks = import ./dns-zone-ssh.nix {
    inherit self lib eval;
  };

  routerClatObservabilityChecks = import ./router-clat-observability.nix {
    inherit self lib eval;
  };

  routerDhcpOption108BoundaryChecks = import ./router-dhcp-option108-boundary.nix {
    inherit self lib eval;
  };

  routerMwanChecks = import ./router-mwan-eval.nix {
    inherit self eval;
  };

  routerHaBoundaryChecks = import ./router-ha-boundaries.nix {
    inherit self lib pkgs nixpkgs system eval;
  };

  routerHaOwnershipChecks = import ./router-ha-ownership.nix {
    inherit self lib eval;
  };

  routerDhcpRelayChecks = import ./router-dhcp-relay.nix {
    inherit self lib eval;
  };

  routerIpv6DownstreamChecks = import ./router-ipv6-downstream.nix {
    inherit self lib eval;
  };

  routerMulticastChecks = import ./router-multicast.nix {
    inherit self lib eval;
  };

  routerIpsecChecks = import ./router-ipsec.nix {
    inherit self lib eval;
  };

  routerTechnitiumZoneReplicationChecks = import ./router-technitium-zone-replication.nix {
    inherit self lib eval;
  };

  routerHomelabLinkChecks = import ./router-homelab-links.nix {
    inherit self lib eval;
  };

  routerHaVrrpAuthChecks = import ./router-ha-vrrp-auth.nix {
    inherit self lib pkgs nixpkgs system eval;
  };

  routerAlertingChecks = import ./router-alerting.nix {
    inherit self lib pkgs nixpkgs system eval;
  };

  routerNdppdChecks = import ./router-ndppd.nix {
    inherit self lib eval;
  };

  routerDashboardServiceControlChecks = import ./router-dashboard-service-control.nix {
    inherit self eval lib pkgs;
  };

  routerNetworkSecurityChecks = import ./router-network-security.nix {
    inherit self lib eval pkgs;
  };

  routerPangolinChecks = import ./router-pangolin.nix {
    inherit self eval;
  };

  routerHaLabChecks = import ./router-ha-lab.nix {
    inherit self lib eval pkgs;
  };

  routerHaPairReadinessChecks = import ./router-ha-pair-readiness.nix {
    inherit self lib eval pkgs;
  };

  routerHaHandoverChecks = import ./router-ha-handover.nix {
    inherit self lib eval pkgs;
  };

  routerctlUnitChecks = import ./routerctl-unit.nix {
    inherit pkgs;
  };

  haStateAndNetworkNamesChecks = import ./ha-state-and-network-names.nix {
    inherit self lib pkgs nixpkgs system;
  };

  routerHaServiceClassesChecks = import ./router-ha-service-classes.nix {
    inherit self lib eval;
  };
  routerHaFenceChecks = import ./router-ha-fence.nix {
    inherit self lib eval pkgs nixpkgs;
  };

  routerStandbyChecks = import ./router-standby.nix {
    inherit self lib eval;
  };

  routerOptimizationsChecks = import ./router-optimizations.nix {
    inherit self lib eval;
  };

  routerAssertionsChecks = import ./router-assertions.nix {
    inherit self lib eval;
  };

  shellLibChecks = import ./shell-lib.nix {
    inherit lib pkgs;
  };

  scriptsBuildChecks = import ./scripts-build.nix {
    inherit self lib eval;
  };

  routerSlicesChecks = import ./router-slices.nix {
    inherit self lib eval;
  };

  vmSmokeCheck = import ./vm/router-basic-smoke.nix {
    inherit self lib pkgs;
  };

  vmKeaHaCheck = import ./vm/router-kea-ha.nix {
    inherit self lib pkgs;
  };

  vmKeaHaHotStandbyCheck = import ./vm/router-kea-ha.nix {
    inherit self lib pkgs;
    mode = "hot-standby";
  };

  vmHaWanFailoverCheck = import ./vm/router-ha-wan-failover.nix {
    inherit self lib pkgs;
  };

  vmHaPppoeCheck = import ./vm/router-ha-pppoe.nix {
    inherit self lib pkgs;
  };

  vmHaWanHealthCheck = import ./vm/router-ha-wan-health.nix {
    inherit self lib pkgs;
  };

  vmHwSensorsCheck = import ./vm/router-hw-sensors.nix {
    inherit self lib pkgs;
  };

  vmSecurityHardenedCheck = import ./vm/router-security-hardened.nix {
    inherit self lib pkgs;
  };

  vmRouterApplyCheck = import ./vm/router-apply.nix {
    inherit self lib pkgs;
  };

  vmHaPairCheck = import ./vm/router-ha-pair.nix {
    inherit self lib pkgs;
  };
  vmHaConntrackSyncCheck = import ./vm/router-ha-conntrack-sync.nix {
    inherit self lib pkgs;
  };

  vmHaPairReadinessCheck = import ./vm/router-ha-pair-readiness.nix {
    inherit self lib pkgs;
  };

  vmInspectionProfilesCheck = import ./vm/router-inspection-profiles.nix {
    inherit self lib pkgs;
  };

  vmHaHandoverCheck = import ./vm/router-ha-handover.nix {
    inherit self lib pkgs;
  };
  vmStandbyCheck = import ./vm/router-standby.nix {
    inherit self lib pkgs;
  };

  vmHaPartitionGuardCheck = import ./vm/router-ha-partition-guard.nix {
    inherit self lib pkgs;
  };

  vmHaObservabilityCheck = import ./vm/router-ha-observability.nix {
    inherit self lib pkgs;
  };

  vmHaServiceClassesCheck = import ./vm/router-ha-service-classes.nix {
    inherit self lib pkgs;
  };

  vmHaVpnFailoverCheck = import ./vm/router-ha-vpn-failover.nix {
    inherit self lib pkgs;
  };

  vmTechnitiumZoneHaCheck = import ./vm/router-technitium-zone-ha.nix {
    inherit self lib pkgs;
  };

  vmTechnitiumStaticHostsCheck = import ./vm/router-technitium-static-hosts.nix {
    inherit self lib pkgs;
  };

  vmDhcpRelayCheck = import ./vm/router-dhcp-relay.nix {
    inherit self lib pkgs;
  };

  vmIpv6DownstreamCheck = import ./vm/router-ipv6-downstream.nix {
    inherit self lib pkgs;
  };

  vmMulticastCheck = import ./vm/router-multicast.nix {
    inherit self lib pkgs;
  };

  vmIpsecCheck = import ./vm/router-ipsec.nix {
    inherit self lib pkgs;
  };

  vmTechnitiumDdnsCheck = import ./vm/router-technitium-ddns.nix {
    inherit self lib pkgs;
  };

  # GOTCHA: these checks read build outputs during evaluation
  # (import-from-derivation: builtins.readFile of a rendered script or file).
  # CI evaluates every system on x86_64, which cannot build aarch64-linux
  # derivations mid-evaluation ("platform mismatch"), so they run on
  # x86_64-linux only. What they check is not architecture-specific.
  # WHY: docs/module-authoring.md#evaluation-tests
  evalTimeBuildChecks = [
    "router-clat-rendered-tayga-conf-eval"
    "router-dashboard-inventory-kea-eval"
    "router-dashboard-inventory-router-dhcp-eval"
    "router-ha-ownership-eval"
    "router-ha-wan-health-eval"
    "router-ndppd-ha-single-active-owner-eval"
    "router-technitium-rfc2136-policy-eval"
    "router-technitium-zone-replication-ha-eval"
    "router-technitium-zone-replication-ha-static-hosts-eval"
    "router-technitium-zone-replication-secondary-eval"
    "router-technitium-zone-replication-shared-tsig-eval"
  ];

  allChecks =
{
  router-opentunnel-eval = import ./router-opentunnel.nix { inherit self eval pkgs; };
  vm-smoke = vmSmokeCheck;
  vm-router-kea-ha = vmKeaHaCheck;
  vm-router-kea-ha-hot-standby = vmKeaHaHotStandbyCheck;
  vm-router-ha-wan-failover = vmHaWanFailoverCheck;
  vm-router-ha-pppoe = vmHaPppoeCheck;

  router-pppoe-ha-eval = eval.mkNixosEvalCheck "router-pppoe-ha-eval" [
    self.nixosModules.router-networking
    self.nixosModules.router-pppoe
    self.nixosModules.router-ha
    (
      { config, ... }:
      {
        services.router-networking = {
          enable = true;
          waitOnline = false;
          routedInterfaces.lan = {
            device = "eth2";
            ipv4Address = "10.0.10.2/24";
          };
        };
        services.router-pppoe = {
          enable = true;
          peerName = "wan";
          interfaceName = "ppp0";
          physicalDevice = "eth1";
          username = "isp-user";
          ha.singleActiveOwner = true;
        };
        services.router-ha = {
          enable = true;
          role = "backup";
          vrrpPasswordFile = "/run/secrets/vrrp";
          virtualIp = "10.0.10.1/24";
          vrrpInterface = "eth2";
          routerAdvertisements.mode = "vrrp-owner";
        };
        assertions = [
          {
            assertion = lib.elem "pppd-wan.service" config.services.router-ha.singleActiveUnits;
            message = "router-pppoe.ha.singleActiveOwner must register pppd-wan.service in singleActiveUnits";
          }
          {
            assertion = !config.services.pppd.peers.wan.autostart;
            message = "router-pppoe.ha.singleActiveOwner must disable pppd peer autostart";
          }
          {
            assertion = config.systemd.services.pppd-wan.wantedBy == [ ];
            message = "router-pppoe.ha.singleActiveOwner must clear pppd-wan.service wantedBy";
          }
          {
            assertion = lib.hasInfix "plugin pppoe.so eth1" config.services.pppd.peers.wan.config;
            message = "router-pppoe must use ppp >= 2.5 plugin pppoe.so";
          }
        ];
      }
    )
  ];
  vm-router-ha-pair = vmHaPairCheck;
  vm-router-ha-conntrack-sync = vmHaConntrackSyncCheck;
  vm-router-ha-pair-readiness = vmHaPairReadinessCheck;
  vm-router-inspection-profiles = vmInspectionProfilesCheck;
  vm-router-ha-handover = vmHaHandoverCheck;
  vm-router-standby = vmStandbyCheck;
  vm-router-ha-partition-guard = vmHaPartitionGuardCheck;
  vm-router-ha-observability = vmHaObservabilityCheck;
  vm-router-ha-service-classes = vmHaServiceClassesCheck;
  vm-router-opentunnel = import ./vm/router-opentunnel.nix { inherit self lib pkgs; };
  vm-router-ha-vpn-failover = vmHaVpnFailoverCheck;
  vm-router-apply = vmRouterApplyCheck;
  vm-router-hw-sensors = vmHwSensorsCheck;
  vm-router-dashboard-health = import ./vm/router-dashboard-health.nix { inherit self lib pkgs; };
  vm-router-dashboard-networkd-leases = import ./vm/router-dashboard-networkd-leases.nix { inherit self lib pkgs; };
  vm-router-dashboard-top-talkers = import ./vm/router-dashboard-top-talkers.nix { inherit self lib pkgs; };
  vm-router-dashboard-attention = import ./vm/router-dashboard-attention.nix { inherit self lib pkgs; };
  vm-router-firewall-flowtable-reload = import ./vm/router-firewall-flowtable-reload.nix { inherit self lib pkgs; };
  vm-router-security-hardened = vmSecurityHardenedCheck;
  vm-router-ha-wan-health = vmHaWanHealthCheck;
  vm-router-technitium-zone-ha = vmTechnitiumZoneHaCheck;
  vm-router-technitium-static-hosts = vmTechnitiumStaticHostsCheck;
  vm-router-technitium-ddns = vmTechnitiumDdnsCheck;
  vm-router-dhcp-relay = vmDhcpRelayCheck;
  vm-router-ipv6-downstream = vmIpv6DownstreamCheck;
  vm-router-multicast = vmMulticastCheck;
  vm-router-ipsec = vmIpsecCheck;

  router-monitoring-hardware-sensors-eval = eval.mkNixosEvalCheck "router-monitoring-hardware-sensors" [
    self.nixosModules.monitoring
    {
      router.monitoring = {
        enable = true;
        hardwareSensors.enable = true;
      };
    }
    ({ config, ... }:
      let
        node = config.services.prometheus.exporters.node;
        dash = builtins.fromJSON config.environment.etc."grafana-dashboards/router-hardware.json".text;
        exprs = map (p: (builtins.head (p.targets or [ { expr = ""; } ])).expr) dash.dashboard.panels;
      in
      {
        assertions = [
          {
            assertion = builtins.elem "textfile" node.enabledCollectors
              && builtins.elem "--collector.textfile.directory=/run/router-hw-sensors" node.extraFlags;
            message = "hardwareSensors must enable node_exporter's textfile collector on /run/router-hw-sensors.";
          }
          {
            assertion = config.systemd.timers ? router-hw-sensors
              && lib.hasInfix "router-hw-sensors /run/router-hw-sensors" config.systemd.services.router-hw-sensors.serviceConfig.ExecStart;
            message = "hardwareSensors must run router-hw-sensors on a timer into the textfile directory.";
          }
          {
            assertion = dash.dashboard.uid == "router-hardware"
              && builtins.elem "router_nic_asic_temperature_celsius" exprs
              && builtins.elem "router_sfp_temperature_celsius" exprs
              && builtins.elem "node_hwmon_temp_celsius" exprs;
            message = "The Router Hardware dashboard (uid router-hardware) must graph hwmon, NIC ASIC and SFP temperatures.";
          }
        ];
      })
  ];

  # A consumer's services.prometheus.rules entry must not share a file with the
  # built-in alert group: NixOS joins all rules entries into one file and
  # Prometheus reads only the first JSON document (seen on elitedesk).
  router-monitoring-alert-rules-coexist-eval = eval.mkNixosEvalCheck "router-monitoring-alert-rules-coexist" [
    self.nixosModules.monitoring
    {
      router.monitoring = {
        enable = true;
        alerting.enable = true;
      };
      services.prometheus.rules = [ routerMonitoringConsumerRules ];
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion = config.services.prometheus.rules == [ routerMonitoringConsumerRules ];
          message = "router.monitoring must not add entries to services.prometheus.rules; consumers' entries would share one file with it.";
        }
        {
          assertion = builtins.any (f: lib.hasSuffix "router-monitoring.rules.json" (toString f)) config.services.prometheus.ruleFiles;
          message = "router.monitoring.alerting must ship its alert group as a services.prometheus.ruleFiles entry.";
        }
      ];
    })
  ];

  # Every rules file Prometheus loads in that setup must be valid, and the
  # built-in group and the consumer's group must both be present.
  router-monitoring-alert-rules-promtool = pkgs.runCommand "router-monitoring-alert-rules-promtool" {
    nativeBuildInputs = [ pkgs.prometheus.cli or pkgs.prometheus ];
  } ''
    for f in ${lib.escapeShellArgs (map toString routerMonitoringRulesCfg.ruleFiles)} ${pkgs.writeText "consumer.rules" routerMonitoringConsumerRules}; do
      promtool check rules "$f"
    done
    grep -q '"name":"router"' ${lib.escapeShellArgs (map toString routerMonitoringRulesCfg.ruleFiles)}
    touch $out
  '';

  router-monitoring-hardware-sensors-default-off-eval = eval.mkNixosEvalCheck "router-monitoring-hardware-sensors-default-off" [
    self.nixosModules.monitoring
    { router.monitoring.enable = true; }
    ({ config, ... }: {
      assertions = [
        {
          assertion = !(config.systemd.timers ? router-hw-sensors)
            && !(builtins.elem "textfile" config.services.prometheus.exporters.node.enabledCollectors);
          message = "router-hw-sensors must stay off unless router.monitoring.hardwareSensors.enable is set.";
        }
      ];
    })
  ];

  default-module-bundle-eval = eval.mkNixosEvalCheck "default-module-bundle" [
    self.nixosModules.default
  ];

  router-zones-requires-router-firewall-fails-eval = eval.mkNixosEvalFailureCheck "router-zones-requires-router-firewall" [
    self.nixosModules.router-zones
    {
      services.router-zones = {
        enable = true;
        zones.lan.interfaces = [ "eth1" ];
      };
    }
  ];

  exported-module-list-eval = eval.mkNixosEvalCheck "exported-module-list" [
    {
      assertions = [
        {
          assertion = builtins.elem "default" exportedModuleNames;
          message = "nixosModules.default must stay exported.";
        }
        {
          assertion = builtins.elem "router-ddns" exportedModuleNames;
          message = "nixosModules.router-ddns must stay exported.";
        }
        {
          assertion = builtins.elem "router-ndp-proxy" exportedModuleNames;
          message = "nixosModules.router-ndp-proxy must stay exported.";
        }
        {
          assertion = builtins.elem "router-network-security" exportedModuleNames;
          message = "nixosModules.router-network-security must stay exported.";
        }
        {
          assertion = builtins.elem "router-slices" exportedModuleNames;
          message = "nixosModules.router-slices must stay exported.";
        }
      ];
    }
  ];
}
// vpnSmokeChecks
// proFeaturesSmokeChecks
// interfaceFirewallInvariantChecks
// docExampleChecks
// nptv6Checks
// pvdChecks
// routerIpv6RaControlChecks
// keaChecks
// routerDashboardInventoryChecks
// routerDashboardHealthChecks
// routerDashboardTopTalkersChecks
// routerDashboardAttentionChecks
// routerSecretFileChecks
// routerDashboardFirewallChecks
// routerDashboardServiceControlChecks
// routerNetworkSecurityChecks
// routerPangolinChecks
// routerSecurityHardeningChecks
// routerZonesChecks
// routerClatObservabilityChecks
// routerObservabilityChecks
// dnsZoneSshChecks
// routerDhcpOption108BoundaryChecks
// routerMwanChecks
// routerHaBoundaryChecks
// routerHaOwnershipChecks
// routerHaVrrpAuthChecks
// routerAlertingChecks
// routerHomelabLinkChecks
// routerTechnitiumZoneReplicationChecks
// routerDhcpRelayChecks
// routerIpv6DownstreamChecks
// routerMulticastChecks
// routerIpsecChecks
// routerHaLabChecks
// routerHaPairReadinessChecks
// routerHaHandoverChecks
// routerctlUnitChecks
// haStateAndNetworkNamesChecks
// routerHaServiceClassesChecks
// routerHaFenceChecks
// routerNdppdChecks
// routerStandbyChecks
// routerOptimizationsChecks
// routerAssertionsChecks
// shellLibChecks
// scriptsBuildChecks
// routerSlicesChecks
// lib.mapAttrs' (
  name: module:
  lib.nameValuePair "module-${name}-import-eval" (
    eval.mkNixosEvalCheck "module-${name}-import" [
      module
    ]
  )
) self.nixosModules
;
in
# INVARIANT: a name in evalTimeBuildChecks that no longer exists fails
# evaluation, so the list cannot silently go stale.
assert lib.all (name: allChecks ? ${name}) evalTimeBuildChecks;
if system == "x86_64-linux" then allChecks else builtins.removeAttrs allChecks evalTimeBuildChecks
