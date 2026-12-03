{
  self,
  lib,
  eval,
  pkgs,
  nixpkgs,
}:

# The abort fence (router-4gf): keepalived wiring, coexistence with a
# consumer's own keepalived conditions, and routerctl fence/unfence.
let
  routerctlSrc = ../pkgs/router-diag/routerctl.py;
  fenceFile = "/var/lib/router-ha/fenced";

  node = extra: [
    self.nixosModules.router-ha
    (lib.recursiveUpdate {
      networking.hostName = lib.mkForce "router1";
      services.router-ha = {
        enable = true;
        role = "master";
        vrrpInterface = "eth2";
        virtualIp = "10.0.10.1/24";
        vrrpPasswordFile = "/run/secrets/vrrp-password";
      };
    } extra)
  ];

  check = name: modules: assertions: eval.mkNixosEvalCheck name (modules ++ [ ({ config, ... }: { assertions = assertions config; }) ]);
in
{
  router-ha-fence-eval =
    check "router-ha-fence"
      (node {
        services.router-ha.fence.guards = [ "/run/current-system/sw/bin/true" "/run/current-system/sw/bin/true" ];
        # A consumer's own fence, as nix-clan-homelab's router-role sets.
        systemd.services.keepalived.unitConfig.ConditionPathExists = "!/var/lib/router-failover/demoted";
      })
      (config:
        let
          ka = config.services.keepalived;
          conditions = config.systemd.services.keepalived.unitConfig.ConditionPathExists;
        in
        [
          {
            assertion = lib.elem "router_ha_fence" ka.vrrpInstances.main.trackScripts;
            message = "router-ha must track router_ha_fence.";
          }
          {
            # SECURITY: weight 0 is FAULT; a weight would only lower priority,
            # and a fenced node could still win against a weaker peer.
            assertion = ka.vrrpScripts.router_ha_fence.weight == 0;
            message = "router_ha_fence must use weight 0 (FAULT on refusal).";
          }
          {
            assertion = lib.elem "!${fenceFile}" conditions && lib.elem "!/var/lib/router-failover/demoted" conditions;
            message = "keepalived must keep both the router-ha fence condition and the consumer's own.";
          }
          {
            # Per-guard deadlines: keepalived's timeout covers every guard's
            # 5 s plus margin, so healthy guards cannot add up to a refusal.
            assertion = ka.vrrpScripts.router_ha_fence.timeout == 5 * 2 + 2;
            message = "router_ha_fence's timeout must cover each guard's own 5 s deadline.";
          }
          {
            assertion = lib.elem "d /var/lib/router-ha 0755 root root -" config.systemd.tmpfiles.rules;
            message = "the fence directory must exist for routerctl ha fence.";
          }
        ]);

  router-ha-fence-relative-guard-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-fence-relative-guard" (node {
    services.router-ha.fence.guards = [ "check-peer" ];
  });

  # Builds keepalived's config, so the fence script and its guards pass shellcheck.
  router-ha-fence-scripts-build = eval.mkNixosUnitsBuildCheck "router-ha-fence-scripts" [ "keepalived" ] (node {
    services.router-ha.fence.guards = [ "/run/current-system/sw/bin/true" ];
  });

  # The generated fence script itself: two healthy 3 s guards pass (6 s in
  # all, more than one guard's deadline), one 7 s guard is refused.
  router-ha-fence-guard-timeouts =
    let
      fenceScript = guards: (nixpkgs.lib.nixosSystem {
        inherit (pkgs.stdenv.hostPlatform) system;
        modules = node { services.router-ha.fence.guards = guards; } ++ [
          { boot.loader.grub.enable = false; fileSystems."/".device = "none"; system.stateVersion = "25.11"; }
        ];
      }).config.services.keepalived.vrrpScripts.router_ha_fence.script;
      sleepy = seconds: pkgs.writeShellScript "guard-${toString seconds}s" "sleep ${toString seconds}";
    in
    pkgs.runCommand "router-ha-fence-guard-timeouts" { } ''
      ${fenceScript [ (sleepy 3) (sleepy 3) ]} || { echo "two healthy 3 s guards were refused" >&2; exit 1; }
      if ${fenceScript [ (sleepy 7) ]}; then echo "a 7 s guard was not refused" >&2; exit 1; fi
      touch $out
    '';

  # routerctl: the fenced flag, the readiness gate on either node, and
  # fence/unfence writing and clearing the marker.
  router-ha-fence-unit = pkgs.runCommand "router-ha-fence-unit" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    python3 - ${routerctlSrc} <<'EOF'
    import importlib.util
    import io
    import os
    import sys
    import tempfile
    import types
    from contextlib import redirect_stdout

    spec = importlib.util.spec_from_file_location("routerctl", sys.argv[1])
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    assert mod.HA_FENCE_FILE == "${fenceFile}", mod.HA_FENCE_FILE

    def node(name, role, fenced=False):
        return {
            "node": name,
            "vrrp": {
                "available": True,
                "role": role,
                "keepalived_active": True,
                "wan_health_pinned": False,
                "handover_pinned": False,
                "fenced": fenced,
            },
            "conntrack": {"configured": False, "active": False},
            "kea_ha": {"configured": False},
            "dns": {"configured": False},
        }

    ok = mod.evaluate_pair_readiness(node("r1", "master"), node("r2", "backup"), True)
    assert "fenced" not in ok["reasons"], ok
    for local, peer, where in (
        (node("r1", "master", fenced=True), node("r2", "backup"), "local"),
        (node("r1", "master"), node("r2", "backup", fenced=True), "peer"),
    ):
        res = mod.evaluate_pair_readiness(local, peer, True)
        assert res["ready"] is False and "fenced" in res["reasons"], res
        assert any(c["code"] == "fenced" and c["node"] == where for c in res["checks"]), res

    metrics = mod.format_ha_prometheus_metrics({"vrrp": {"available": True, "role": "fault", "fenced": True}})
    assert "router_ha_fenced 1" in metrics, metrics
    metrics = mod.format_ha_prometheus_metrics({"vrrp": {"available": True, "role": "backup"}})
    assert "router_ha_fenced 0" in metrics, metrics

    tmp = tempfile.mkdtemp()
    mod.HA_FENCE_FILE = os.path.join(tmp, "state", "fenced")
    started = []
    mod.run_cmd = lambda cmd, timeout=5: (started.append(cmd), (0, "", ""))[1]
    args = types.SimpleNamespace(json=True)

    with redirect_stdout(io.StringIO()):
        assert mod.cmd_ha_fence(args, True) == 0
    assert os.path.exists(mod.HA_FENCE_FILE)
    assert started == [], "fence must not touch keepalived; the track script faults it"

    with redirect_stdout(io.StringIO()):
        assert mod.cmd_ha_fence(args, False) == 0
    assert not os.path.exists(mod.HA_FENCE_FILE)
    # --no-block: keepalived's peer wait may outlast any fixed timeout here.
    assert started == [["systemctl", "start", "--no-block", "keepalived.service"]], started

    # unfence is idempotent, and reports a start systemd would not queue.
    mod.run_cmd = lambda cmd, timeout=5: (1, "", "Unit failed")
    out = io.StringIO()
    with redirect_stdout(out):
        assert mod.cmd_ha_fence(args, False) == 1
    assert "queueing keepalived's start failed" in out.getvalue(), out.getvalue()
    print("fence unit checks passed")
    EOF
    touch $out
  '';
}
