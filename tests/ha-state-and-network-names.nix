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
  routerctlSrc = ../pkgs/router-diag/routerctl.py;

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
        expected = {
            "HA_ROLE_FILE": state["files"]["role"],
            "HA_PENALTY_FILE": state["files"]["wanPenalty"],
            "HA_CONNTRACK_LAST_SYNC_FILE": state["files"]["conntrackLastSync"],
            "HA_HANDOVER_UNTIL_FILE": state["files"]["handoverUntil"],
            "HA_HANDOVER_YIELD_FILE": state["files"]["handoverYieldUntil"],
            "HA_PARTITION_GUARD_FILE": state["files"]["partitionGuard"],
            "HA_PAIR_CONFIG_FILE": state["pairConfigFile"],
        }
        for attr, path in expected.items():
            actual = getattr(rc, attr)
            assert actual == path, f"{attr}: routerctl has {actual!r}, ha-state.nix has {path!r}"
        PY
        touch "$out"
      '';
}
