{
  self,
  lib,
  pkgs,
}:

# Multi-node VM acceptance test for `routerctl ha handover` (router-23p).
# Proves:
#   1. Mutation without peer readiness (conntrackd stopped on BACKUP) fails
#      cleanly without handing over or writing handover hold files.
#   2. Planned handover never stops keepalived (MainPID unchanged), shifts
#      MASTER + WAN lease cleanly to router2, and a live NATed TCP download
#      survives the handover intact.
#   3. Preemption is suppressed for the hold duration, then hand-back occurs
#      cleanly after the hold expires (and the NATed stream survives hand-back).
#   4. `--cancel` lifts a long hold early and triggers clean hand-back.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) isp mkRouter;

  streamPort = 9000;

  haModule = local: peer: lanIp: { pkgs, ... }: {
    imports = [ self.nixosModules.router-firewall ];
    systemd.network.networks."20-router-lan".routes = [
      {
        Gateway = "10.0.10.1";
        Metric = 2000;
      }
    ];
    services.router-firewall = {
      enable = true;
      wanInterfaces = [ "eth1" ];
      lanInterfaces = [ "eth2" ];
      managementInterfaces = [ "eth3" ];
    };
    services.router-ha = {
      peerWaitSec = 0;
      preemptDelay = 10;
      # A consumer guard: refuses promotion while the test's flag exists.
      fence.guards = [ (pkgs.writeShellScript "fence-test-guard" "! test -e /run/fence-guard-refuse") ];
      conntrackSync = {
        enable = true;
        interface = "eth3";
        localAddress = local;
        peerAddress = peer;
        ignoreAddresses = [ lanIp ];
      };
    };
    environment.systemPackages = [
      self.packages.${pkgs.stdenv.hostPlatform.system}.routerctl
    ];
  };

  streamServer = pkgs.writeText "handover-stream-server.py" ''
    import socket, threading, time
    def serve(conn):
        n = 0
        try:
            while True:
                n += 1
                conn.sendall(f"{n}\n".encode())
                time.sleep(0.2)
        except OSError:
            pass
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("198.51.100.1", ${toString streamPort}))
    s.listen()
    while True:
        c, _ = s.accept()
        threading.Thread(target=serve, args=(c,), daemon=True).start()
  '';

  streamClient = pkgs.writeText "handover-stream-client.py" ''
    import os, socket
    s = socket.create_connection(("198.51.100.1", ${toString streamPort}), timeout=10)
    s.settimeout(60)
    lines = 0
    buf = b""
    try:
        while True:
            data = s.recv(4096)
            if not data:
                raise OSError("server closed the stream")
            buf += data
            lines += buf.count(b"\n")
            buf = buf.rsplit(b"\n", 1)[-1]
            with open("/tmp/stream-count.tmp", "w") as f:
                f.write(str(lines))
            os.replace("/tmp/stream-count.tmp", "/tmp/stream-count")
    except OSError as e:
        with open("/tmp/stream-error", "w") as f:
            f.write(repr(e))
  '';
in
mkRouterTest {
  name = "router-ha-handover";

  nodes = {
    isp = { pkgs, ... }: {
      imports = [ isp ];
      systemd.services.stream-server = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 ${streamServer}";
          Restart = "always";
        };
      };
    };

    router1 = mkRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
      mgmtAddress = "192.168.100.2/24";
      extraModule = haModule "192.168.100.2" "192.168.100.3" "10.0.10.2";
    };

    router2 = mkRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
      mgmtAddress = "192.168.100.3/24";
      extraModule = haModule "192.168.100.3" "192.168.100.2" "10.0.10.3";
    };

    client = { pkgs, ... }: {
      virtualisation.vlans = [ 2 ];
      networking = {
        useNetworkd = true;
        useDHCP = false;
        firewall.enable = false;
      };
      systemd.network.networks."10-lan" = {
        matchConfig.Name = "eth1";
        address = [ "10.0.10.50/24" ];
        gateway = [ "10.0.10.1" ];
      };
      environment.systemPackages = [ pkgs.python3 ];
    };
  };

  testScript = ''
    import json
    import time

    def wait_role(r, want, timeout=90):
        r.wait_until_succeeds(f"grep -qx {want} /run/router-ha/role", timeout=timeout)

    def ha_pair(node):
        return json.loads(node.succeed("routerctl ha --pair --json"))

    def wait_ready(node, timeout=90):
        last = {}
        def check(_last_try):
            nonlocal last
            last = ha_pair(node)
            return last.get("ready") is True
        try:
            retry(check, timeout)
        except Exception:
            raise AssertionError(f"pair never became ready: {json.dumps(last, indent=2)}")
        return last

    def count():
        return int(client.succeed("cat /tmp/stream-count 2>/dev/null || echo 0").strip())

    def stream_alive():
        return client.execute("test -e /tmp/stream-error")[0] != 0

    def assert_stream_advances(delta=20, timeout=30):
        before = count()
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline and count() < before + delta:
            assert stream_alive(), "stream broke: " + client.succeed("cat /tmp/stream-error")
            time.sleep(0.5)
        assert stream_alive(), "stream broke: " + client.succeed("cat /tmp/stream-error")
        if count() < before + delta:
            r1_ct = router1.succeed("conntrack -L -p tcp --dport ${toString streamPort} 2>&1 || true")
            r2_ct = router2.succeed("conntrack -L -p tcp --dport ${toString streamPort} 2>&1 || true")
            r1_ext = router1.succeed("conntrackd -e 2>&1 | grep 'dport=${toString streamPort}' || true")
            r2_ext = router2.succeed("conntrackd -e 2>&1 | grep 'dport=${toString streamPort}' || true")
            raise AssertionError(
                f"stream stalled at {count()} (was {before})\n"
                f"router1 ct: {r1_ct}\nrouter2 ct: {r2_ct}\n"
                f"router1 ext: {r1_ext}\nrouter2 ext: {r2_ext}"
            )

    start_all()
    isp.wait_for_unit("stream-server.service")
    for r in [router1, router2]:
        r.wait_for_unit("conntrackd.service")
        r.wait_for_unit("router-ha-pair-status.service")
        r.wait_until_succeeds("systemctl is-active keepalived.service", timeout=60)

    with subtest("steady state: router1 is MASTER with WAN lease and pair is ready"):
        wait_role(router1, "master")
        wait_role(router2, "backup")
        router1.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=60)
        client.wait_until_succeeds("ping -c1 -W1 198.51.100.1", timeout=60)
        wait_ready(router1)

    with subtest("mutation: unready peer fails handover cleanly without handing over"):
        router2.succeed("systemctl stop conntrackd.service")
        rc, out = router1.execute("routerctl ha handover --hold-seconds 20 --json")
        assert rc != 0, f"expected handover refusal when peer conntrackd is down, got rc={rc}: {out}"
        payload = json.loads(out)
        assert payload["ok"] is False, payload
        assert "conntrack_stale" in payload.get("reasons", []), payload
        router1.succeed("grep -qx master /run/router-ha/role")
        router1.fail("test -e /run/router-ha/handover-until")
        router1.fail("test -e /run/router-ha/handover-yield-until")

        router2.succeed("systemctl start conntrackd.service")
        wait_ready(router1)

    with subtest("start NATed TCP download and sync flow to router2"):
        client.succeed("systemd-run --unit stream-client python3 ${streamClient}")
        client.wait_until_succeeds("test $(cat /tmp/stream-count 2>/dev/null || echo 0) -gt 15", timeout=30)
        router2.wait_until_succeeds(
            "conntrackd -e 2>/dev/null | grep -q 'dport=${toString streamPort}'",
            timeout=30,
        )

    with subtest("planned handover shifts MASTER to router2 without stopping keepalived and stream survives"):
        ka_pid_before = router1.succeed("systemctl show -p MainPID --value keepalived.service").strip()
        res = json.loads(router1.succeed("routerctl ha handover --hold-seconds 20 --timeout 60 --json"))
        assert res["ok"] is True, res
        assert res["handed_over_to"] == "router2", res
        assert res["keepalived_active"] is True, res

        ka_pid_after = router1.succeed("systemctl show -p MainPID --value keepalived.service").strip()
        assert ka_pid_before == ka_pid_after, f"keepalived restarted/stopped during handover: {ka_pid_before} -> {ka_pid_after}"

        wait_role(router1, "backup", timeout=15)
        wait_role(router2, "master", timeout=15)
        router2.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=30)
        assert_stream_advances(delta=20, timeout=30)

    with subtest("preemption suppressed during hold, then automatic hand-back after hold expires"):
        # preemptDelay is 10s, so staying BACKUP for 12s proves the 20s hold is active.
        time.sleep(12)
        router1.succeed("grep -qx backup /run/router-ha/role")
        router2.succeed("grep -qx master /run/router-ha/role")

        # After the 20s hold + 10s preemptDelay, router1 reclaims MASTER and stream survives.
        wait_role(router1, "master", timeout=60)
        wait_role(router2, "backup", timeout=30)
        router1.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=60)
        assert_stream_advances(delta=20, timeout=30)

    with subtest("--cancel lifts a long handover hold early"):
        wait_ready(router1)
        res = json.loads(router1.succeed("routerctl ha handover --hold-seconds 300 --timeout 60 --json"))
        assert res["ok"] is True, res
        wait_role(router1, "backup", timeout=15)
        wait_role(router2, "master", timeout=15)
        # Wait for router1 to resync the active flow as BACKUP before cancelling the hold.
        router1.wait_until_succeeds(
            "conntrackd -e 2>/dev/null | grep -q 'dport=${toString streamPort}'",
            timeout=30,
        )

        cancel = json.loads(router1.succeed("routerctl ha handover --cancel --json"))
        assert cancel["ok"] is True, cancel
        router1.fail("test -e /run/router-ha/handover-until")
        wait_role(router1, "master", timeout=45)
        wait_role(router2, "backup", timeout=30)
        router1.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=60)
        assert_stream_advances(delta=15, timeout=30)

    def keepalived_pid(r):
        return r.succeed("systemctl show -p MainPID --value keepalived.service").strip()

    def holds_wan(r):
        return r.execute("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'")[0] == 0

    with subtest("abort fence: fencing the MASTER hands over at once and keeps keepalived running"):
        wait_role(router1, "master", timeout=60)
        pid = keepalived_pid(router1)
        res = json.loads(router1.succeed("routerctl ha fence --json"))
        assert res["ok"] is True and res["fenced"] is True, res
        # FAULT, not BACKUP: the track script refuses, so preemptDelay never applies.
        wait_role(router1, "fault", timeout=15)
        wait_role(router2, "master", timeout=15)
        router2.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=30)
        assert keepalived_pid(router1) == pid, "fence must not restart keepalived"
        pair = ha_pair(router2)
        assert any(c["code"] == "fenced" and c["node"] == "peer" for c in pair["checks"]), pair

    with subtest("abort fence: a fenced node stays out of the election across a reboot"):
        router1.shutdown()
        router1.start()
        router1.wait_for_unit("multi-user.target")
        # GOTCHA: ConditionResult reads "no" before systemd evaluates it at
        # all; wait for the evaluation timestamp first.
        router1.wait_until_succeeds(
            "test $(systemctl show -P ConditionTimestampMonotonic keepalived.service) -gt 0", timeout=60
        )
        assert router1.succeed("systemctl show -P ConditionResult keepalived.service").strip() == "no", \
            "keepalived started on a fenced node"
        # Longer than preemptDelay: an unfenced router1 would have taken MASTER back.
        time.sleep(15)
        router1.fail("systemctl is-active --quiet keepalived.service")
        router2.succeed("grep -qx master /run/router-ha/role")
        assert not holds_wan(router1), "fenced router1 took the WAN address"

    with subtest("abort fence: unfence lets router1 rejoin and take MASTER back after preemptDelay"):
        res = json.loads(router1.succeed("routerctl ha unfence --json"))
        assert res["ok"] is True and res["fenced"] is False, res
        router1.wait_until_succeeds("systemctl is-active --quiet keepalived.service", timeout=60)
        wait_role(router1, "master", timeout=60)
        wait_role(router2, "backup", timeout=30)
        router1.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=60)

    with subtest("fence guard: a failing consumer guard refuses promotion, and passing again rejoins"):
        router1.succeed("touch /run/fence-guard-refuse")
        wait_role(router1, "fault", timeout=15)
        wait_role(router2, "master", timeout=15)
        router1.succeed("rm /run/fence-guard-refuse")
        wait_role(router1, "master", timeout=60)
        wait_role(router2, "backup", timeout=30)
  '';
}
