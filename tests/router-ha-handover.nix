{
  self,
  lib,
  pkgs,
  eval,
}:

let
  routerctlSrc = ../pkgs/router-diag/routerctl.py;
in
{
  # Eval check: planned handover keepalived track scripts, weights, pair.json
  # WAN metadata, and ExecStartPre cleanup (router-23p).
  router-ha-handover-eval = eval.mkNixosEvalCheck "router-ha-handover" [
    self.nixosModules.router-ha
    {
      networking.hostName = lib.mkForce "router1";
      systemd.network.networks."10-wan".matchConfig.Name = "eth1";
      services.router-ha = {
        enable = true;
        role = "master";
        vrrpInterface = "eth2";
        virtualIp = "10.0.10.1/24";
        vrrpPasswordFile = "/run/secrets/vrrp-password";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
        };
      };
    }
    ({ config, ... }:
      let
        ka = config.services.keepalived;
        instance = ka.vrrpInstances.main;
        pairJson = builtins.fromJSON config.environment.etc."router-ha/pair.json".text;
      in
      {
        assertions = [
          {
            assertion = lib.elem "router_ha_handover_yield" instance.trackScripts
              && lib.elem "router_ha_handover_pin" instance.trackScripts;
            message = "router-ha must track both router_ha_handover_yield and router_ha_handover_pin.";
          }
          {
            # INVARIANT: weight 0 forces momentary FAULT (bypasses peer preempt_delay);
            # weight -253 pins priority to 1 for the hold duration.
            assertion = ka.vrrpScripts.router_ha_handover_yield.weight == 0
              && ka.vrrpScripts.router_ha_handover_pin.weight == -253;
            message = "router_ha_handover_yield must use weight 0 and router_ha_handover_pin weight -253.";
          }
          {
            assertion = pairJson.wan.enabled == true && pairJson.wan.interface == "eth1";
            message = "pair.json must expose WAN ownership metadata for handover verification.";
          }
        ];
      })
  ];

  # Unit check: peer_wan_ready(), handover_pinned readiness gate, and
  # cmd_ha_handover() refusal when pair is not ready.
  router-ha-handover-unit = pkgs.runCommand "router-ha-handover-unit" {
    nativeBuildInputs = [ pkgs.python3 ];
  } ''
    python3 - ${routerctlSrc} <<'EOF'
    import importlib.util
    import os
    import sys
    import tempfile
    import types

    spec = importlib.util.spec_from_file_location("routerctl", sys.argv[1])
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    # 1. peer_wan_ready() checks
    base_peer = {
        "vrrp": {"wan_health_pinned": False},
        "wan": {
            "configured": True,
            "available": True,
            "operstate": "up",
            "ipv4_addresses": ["198.51.100.50/24"],
            "ipv6_addresses": ["2001:db8::50/64"],
            "has_default_v4": True,
            "has_default_v6": True,
            "ipv4_forwarding": True,
            "ipv6_forwarding": True,
        },
    }
    ok, err = mod.peer_wan_ready(base_peer, expect_v6=True)
    assert ok and err is None, (ok, err)

    no_v4_fwd = {"vrrp": {"wan_health_pinned": False}, "wan": {**base_peer["wan"], "ipv4_forwarding": False}}
    ok, err = mod.peer_wan_ready(no_v4_fwd, expect_v6=False)
    assert not ok and "IPv4 forwarding" in err, (ok, err)

    no_v6_fwd = {"vrrp": {"wan_health_pinned": False}, "wan": {**base_peer["wan"], "ipv6_forwarding": False}}
    ok, err = mod.peer_wan_ready(no_v6_fwd, expect_v6=True)
    assert not ok and "IPv6 forwarding" in err, (ok, err)

    no_v4_lease = {"vrrp": {"wan_health_pinned": False}, "wan": {**base_peer["wan"], "ipv4_addresses": []}}
    ok, err = mod.peer_wan_ready(no_v4_lease, expect_v6=False)
    assert not ok and "IPv4 lease" in err, (ok, err)

    pinned_peer = {"vrrp": {"wan_health_pinned": True}, "wan": base_peer["wan"]}
    ok, err = mod.peer_wan_ready(pinned_peer, expect_v6=False, expect_wan=True)
    assert not ok and "pinned" in err, (ok, err)

    # Regression: peer without wan metadata (older revision) must fail when expect_wan=True
    missing_wan = {"vrrp": {"wan_health_pinned": False}}
    ok, err = mod.peer_wan_ready(missing_wan, expect_v6=False, expect_wan=True)
    assert not ok and "did not report WAN state" in err, (ok, err)

    # 2. cmd_ha_handover() refuses priority 255 (VRRP address owner) before writing files
    with tempfile.TemporaryDirectory() as td:
        mod.HA_HANDOVER_UNTIL_FILE = os.path.join(td, "handover-until")
        mod.HA_HANDOVER_YIELD_FILE = os.path.join(td, "handover-yield-until")
        orig_get_pair = mod.get_ha_pair_data
        mod.get_ha_pair_data = lambda **kwargs: {
            "ready": True,
            "reasons": [],
            "local": {"vrrp": {"available": True, "role": "master", "configured_priority": 255}, "wan": {"configured": False}},
            "peer": {"node": "router2"},
        }
        try:
            args = types.SimpleNamespace(
                json=True, cancel=False, hold_seconds=30, hold_minutes=15.0,
                timeout=10, peer_url=None, peer_file=None, conntrack_max_age=120,
            )
            rc = mod.cmd_ha_handover(args)
            assert rc == 1, rc
            assert not os.path.exists(mod.HA_HANDOVER_UNTIL_FILE)
        finally:
            mod.get_ha_pair_data = orig_get_pair

    # 2. cmd_ha_handover() refuses without writing handover files when pair is unready
    with tempfile.TemporaryDirectory() as td:
        mod.HA_HANDOVER_UNTIL_FILE = os.path.join(td, "handover-until")
        mod.HA_HANDOVER_YIELD_FILE = os.path.join(td, "handover-yield-until")

        orig_get_pair = mod.get_ha_pair_data
        mod.get_ha_pair_data = lambda **kwargs: {
            "ready": False,
            "reasons": ["conntrack_stale"],
            "local": {"vrrp": {"available": True, "role": "master"}, "wan": {"configured": False}},
            "peer": {"node": "router2"},
        }
        try:
            args = types.SimpleNamespace(
                json=True,
                cancel=False,
                hold_seconds=30,
                hold_minutes=15.0,
                timeout=10,
                peer_url=None,
                peer_file=None,
                conntrack_max_age=120,
            )
            rc = mod.cmd_ha_handover(args)
            assert rc == 1, rc
            assert not os.path.exists(mod.HA_HANDOVER_UNTIL_FILE)
            assert not os.path.exists(mod.HA_HANDOVER_YIELD_FILE)

            # 3. --cancel clears existing handover files cleanly
            mod.write_atomic(mod.HA_HANDOVER_UNTIL_FILE, "9999999999\n")
            mod.write_atomic(mod.HA_HANDOVER_YIELD_FILE, "9999999999\n")
            args.cancel = True
            rc = mod.cmd_ha_handover(args)
            assert rc == 0, rc
            assert not os.path.exists(mod.HA_HANDOVER_UNTIL_FILE)
            assert not os.path.exists(mod.HA_HANDOVER_YIELD_FILE)
        finally:
            mod.get_ha_pair_data = orig_get_pair

    # 4. run_cmd enforces timeout and returns rc=124
    rc_t, _, err_t = mod.run_cmd([sys.executable, "-c", "import time; time.sleep(5)"], timeout=0.1)
    assert rc_t == 124 and "timed out" in err_t, (rc_t, err_t)

    print("router-ha-handover unit tests passed")
    EOF
    touch "$out"
  '';
}
