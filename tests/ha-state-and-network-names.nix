# Eval and protocol-parity checks for modules/lib/ha-state.nix and
# services.router-networking.networkNames (discussion 25 / router-edj).
{
  self,
  lib,
  pkgs,
  nixpkgs,
  system,
}:
let
  haState = import ../modules/lib/ha-state.nix;
  haMetrics = import ../modules/lib/ha-metrics.nix;
  routerctlSrc = ../pkgs/router-diag/routerctl.py;

  alertCfg = (nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      self.nixosModules.router-alerting
      {
        networking.hostName = "router-ha-metrics-check";
        system.stateVersion = "25.11";
        fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
        boot.loader.grub.devices = [ "nodev" ];
        services.router-alerting = {
          enable = true;
          ntfy = { enable = true; urlFile = "/run/secrets/ntfy-url"; };
          haRules.enable = true;
        };
      }
    ];
  }).config;

  netCfg = (nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      self.nixosModules.router-networking
      self.nixosModules.router-ha
      {
        services.router-networking = {
          enable = true;
          wan = {
            device = "wan0";
            mode = "dhcp";
          };
          routedInterfaces.lan = {
            device = "lan0";
            ipv4Address = "10.10.10.2/16";
            ipv6SendRA = true;
          };
        };
        services.router-ha = {
          enable = true;
          role = "master";
          virtualIp = "10.10.10.1/16";
          vrrpInterface = "lan0";
          vrrpId = 51;
          wan = {
            enable = true;
            interface = "wan0";
            clonedMac = "02:76:c6:01:2a:b0";
          };
        };
      }
    ];
  }).config;
in
{
  router-networking-network-names =
    let
      nn = netCfg.services.router-networking.networkNames;
      ha = netCfg.services.router-ha;
    in
    assert lib.assertMsg (nn.wan.primary == "10-router-wan-primary") "networkNames.wan.primary mismatch";
    assert lib.assertMsg (nn.routed.lan == "20-router-lan") "networkNames.routed.lan mismatch";
    assert lib.assertMsg (netCfg.systemd.network.networks ? ${nn.wan.primary}) "wan network missing";
    assert lib.assertMsg (netCfg.systemd.network.networks ? ${nn.routed.lan}) "routed network missing";
    assert lib.assertMsg (ha.wan.network == nn.wan.primary) "router-ha wan.network must resolve from networkNames";
    assert lib.assertMsg (ha.vrrpNetwork == nn.routed.lan) "router-ha vrrpNetwork must resolve from networkNames";
    assert lib.assertMsg (ha.routerAdvertisements.networks == [ nn.routed.lan ]) "router-ha RA networks must resolve from networkNames";
    pkgs.runCommand "router-networking-network-names" { } "touch $out";

  router-ha-state-protocol-parity =
    pkgs.runCommand "router-ha-state-protocol-parity"
      {
        nativeBuildInputs = [ pkgs.python3 ];
        haStateJson = builtins.toJSON haState;
        haMetricsJson = builtins.toJSON haMetrics;
        haRulesFile = alertCfg.services.router-alerting.haRules.ruleFile;
      }
      ''
        python3 - ${routerctlSrc} <<'PY'
        import importlib.util
        import json
        import os
        import sys

        spec = importlib.util.spec_from_file_location("routerctl", sys.argv[1])
        assert spec is not None and spec.loader is not None
        rc = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rc)

        state = json.loads(os.environ["haStateJson"])
        metrics_cfg = json.loads(os.environ["haMetricsJson"])
        expected = {
            "HA_ROLE_FILE": state["files"]["role"],
            "HA_PENALTY_FILE": state["files"]["wanPenalty"],
            "HA_WAN_YIELD_REASON_FILE": state["files"]["wanYieldReason"],
            "HA_WAN_PROBE_JSON_FILE": state["files"]["wanProbeJson"],
            "HA_RECOVERY_JSON_FILE": state["files"]["recoveryJson"],
            "HA_TRANSITIONS_JSON_FILE": state["files"]["transitionsJson"],
            "HA_PEER_SERVICES_JSON_FILE": state["files"]["peerServicesJson"],
            "HA_CONNTRACK_LAST_SYNC_FILE": state["files"]["conntrackLastSync"],
            "HA_HANDOVER_UNTIL_FILE": state["files"]["handoverUntil"],
            "HA_HANDOVER_YIELD_FILE": state["files"]["handoverYieldUntil"],
            "HA_PARTITION_GUARD_FILE": state["files"]["partitionGuard"],
            "HA_FENCE_FILE": state["fenceFile"],
            "HA_PAIR_CONFIG_FILE": state["pairConfigFile"],
            "HA_EVENT_SYSLOG_TAG": metrics_cfg["eventSyslogTag"],
        }
        for attr, path in expected.items():
            actual = getattr(rc, attr)
            assert actual == path, f"{attr}: routerctl has {actual!r}, lib has {path!r}"

        # Verify every canonical metric name in modules/lib/ha-metrics.nix is
        # emitted by format_ha_prometheus_metrics() and referenced by alert rules.
        sample_local = {
            "node": "router1",
            "vrrp": {
                "available": True,
                "role": "master",
                "wan_health_pinned": True,
                "partition_guard_active": True,
            },
            "services": {
                "pangolin": {
                    "name": "pangolin",
                    "unit": "pangolin.service",
                    "ha_class": "preferred-node-only",
                    "preferred_node": "router1",
                    "active": True,
                },
            },
            "conntrack": {"available": True, "last_sync_age_seconds": 12},
            "kea_ha": {"configured": True, "available": True, "state": "partner-down"},
            "transitions": {
                "counts": {"master:vrrp_election": 2},
                "last_timestamp": {"master:vrrp_election": 1700000000.0},
            },
            "wan_probe": {
                "targets": [
                    {"target": "1.1.1.1", "family": "ipv4", "loss": 0, "rtt_seconds": 0.012},
                    {"target": "2606:4700:4700::1111", "family": "ipv6", "loss": 1, "rtt_seconds": None},
                ]
            },
            "recovery": {
                "pd_prefix_count": 1,
                "ipv4": {
                    "lease_timestamp": 1700000001.0,
                    "forwarding_recovered_timestamp": 1700000002.0,
                    "forwarding_recovery_duration_seconds": 1.2,
                },
                "ipv6": {
                    "lease_timestamp": 1700000003.0,
                    "forwarding_recovered_timestamp": 1700000004.0,
                    "forwarding_recovery_duration_seconds": 2.4,
                },
            },
        }
        prom_text = rc.format_ha_prometheus_metrics(
            sample_local,
            peer_data={"vrrp": {"available": True, "role": "master"}},
            peer_reachable=True,
        )
        for key, metric_name in metrics_cfg["metrics"].items():
            assert f"# TYPE {metric_name} " in prom_text, (
                f"canonical metric {key} ({metric_name}) missing from format_ha_prometheus_metrics()"
            )

        with open(os.environ["haRulesFile"], encoding="utf-8") as f:
            rules_doc = json.load(f)
        rules = rules_doc["groups"][0]["rules"]
        rule_names = {r["alert"] for r in rules}
        expected_alerts = set(metrics_cfg["alerts"].values())
        assert rule_names == expected_alerts, f"HA alert rules mismatch: got {rule_names}, expected {expected_alerts}"
        all_exprs = " ".join(r["expr"] for r in rules)
        for alert_metric_key in ("vrrpRole", "dualMaster", "peerReachable", "wanPinned", "conntrackSyncAgeSeconds", "keaPartnerDown", "partitionGuardActive", "preferredNodeServiceUp"):
            mname = metrics_cfg["metrics"][alert_metric_key]
            assert mname in all_exprs, f"HA alert rules do not reference canonical metric {mname}"
        PY
        touch "$out"
      '';
}
