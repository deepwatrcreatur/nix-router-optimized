{
  self,
  lib,
  pkgs,
}:

# Inspection profiles (router-h99): a services.router-network-security
# suricata profile on the lan -> wan zone pair, on a VRRP pair with
# router-firewall's nftables flowtable. A long-lived LAN-to-ISP stream is
# established, and only then (well past the point a flowtable would have
# offloaded it) does the ISP put a signature into the stream. Suricata must
# alert, and no inspected interface may be in the flowtable. The MASTER then loses power and
# the check repeats, with a fresh long-lived stream, on the new MASTER.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) isp mkRouter;

  streamPort = 9000;

  # Alert-only local rules; the beacon travels ISP -> LAN, inside a stream
  # that the LAN client opened.
  profileRules = [
    ''alert tcp any ${toString streamPort} -> any any (msg:"profile beacon before failover"; flow:established,to_client; content:"BEACON-before"; sid:9000001; rev:1;)''
    ''alert tcp any ${toString streamPort} -> any any (msg:"profile beacon after failover"; flow:established,to_client; content:"BEACON-after"; sid:9000002; rev:1;)''
  ];

  profileModule = {
    imports = [
      self.nixosModules.router-firewall
      self.nixosModules.router-zones
      self.nixosModules.router-network-security
    ];

    virtualisation.memorySize = 2048;

    services.router-firewall = {
      enable = true;
      wanInterfaces = [ "eth1" ];
      lanInterfaces = [ "eth2" ];
      managementInterfaces = [ "eth3" ];
    };

    services.router-zones = {
      enable = true;
      zones = {
        wan.interfaces = [ "eth1" ];
        lan.interfaces = [ "eth2" ];
      };
      policies = [
        {
          fromZone = "lan";
          toZone = "wan";
          action = "accept";
        }
      ];
    };

    services.router-ha = {
      peerWaitSec = 0;
      preemptDelay = 15;
      wan.healthCheck = {
        enable = true;
        startupGraceSec = 10;
      };
    };

    services.router-network-security = {
      enable = true;
      suricata = {
        enable = true;
        captureBackend = "af-packet";
        profiles.lan-egress = {
          fromZone = "lan";
          toZone = "wan";
          rules = profileRules;
        };
        # GOTCHA: the VM's virtio NICs hand Suricata packets with partial
        # checksums; without this it drops them as invalid.
        extraSettings.af-packet = lib.imap0 (index: iface: {
          interface = iface;
          cluster-id = toString (99 + index);
          cluster-type = "cluster_flow";
          defrag = "yes";
          checksum-checks = "no";
        }) [ "eth1" "eth2" ];
      };
    };

    environment.systemPackages = [ pkgs.conntrack-tools ];
  };

  # Sends a numbered line every 200 ms and, once /tmp/beacon names a tag,
  # one BEACON-<tag> line per connection.
  streamServer = pkgs.writeText "stream-server.py" ''
    import os, socket, threading, time
    def serve(conn):
        n = 0
        sent = None
        try:
            while True:
                n += 1
                # WHY: keep advancing TCP reassembly past Suricata's inspection
                # chunk size, including after the one-shot beacon.
                conn.sendall(f"{n} {'x' * 1024}\n".encode())
                try:
                    tag = open("/tmp/beacon").read().strip()
                except OSError:
                    tag = None
                if tag and tag != sent:
                    conn.sendall(f"BEACON-{tag}\n".encode())
                    sent = tag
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

  streamClient = pkgs.writeText "stream-client.py" ''
    import os, socket, sys
    tag = sys.argv[1]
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
            with open(f"/tmp/stream-count-{tag}.tmp", "w") as f:
                f.write(str(lines))
            os.replace(f"/tmp/stream-count-{tag}.tmp", f"/tmp/stream-count-{tag}")
    except OSError as e:
        with open(f"/tmp/stream-error-{tag}", "w") as f:
            f.write(repr(e))
  '';
in
mkRouterTest {
  name = "router-inspection-profiles";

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
      extraModule = {
        imports = [ profileModule ];
        specialisation.no-flowtable-devices.configuration.services.router-firewall.flowtable.excludeInterfaces = [ "eth3" ];
      };
    };

    router2 = mkRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
      mgmtAddress = "192.168.100.3/24";
      extraModule = profileModule;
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
    def wait_role(r, want, timeout=90):
        r.wait_until_succeeds(f"grep -qx {want} /run/router-ha/role", timeout=timeout)

    def count(tag):
        return int(client.succeed(f"cat /tmp/stream-count-{tag} 2>/dev/null || echo 0").strip())

    def stream_alive(tag):
        return client.execute(f"test -e /tmp/stream-error-{tag}")[0] != 0

    def alerted(router, sid):
        return router.execute(f"grep -q '\"signature_id\":{sid}' /var/log/suricata/eve.json")[0] == 0

    def assert_fast_path_closed(router):
        # GOTCHA: `flow add` still sets [OFFLOAD] on the conntrack entry of a
        # flow that crosses excluded interfaces, so the flag proves nothing.
        # The fast path starts at the flowtable's ingress hook, which is
        # attached only to its devices: no inspected interface may be one.
        out = router.succeed("conntrack -L -p tcp --dport ${toString streamPort} 2>/dev/null || true")
        assert "dport=${toString streamPort}" in out, f"the stream is not in conntrack: {out}"
        devices = router.succeed("nft list flowtable inet filter f 2>/dev/null || true")
        assert "eth1" not in devices and "eth2" not in devices, f"an inspected interface is in the flowtable: {devices}"

    def signature_after_age(router, tag, sid, age=20):
        # The stream is old enough that an un-excluded flowtable would have
        # offloaded it (router-ha-conntrack-sync sees that within seconds).
        client.wait_until_succeeds(f"test $(cat /tmp/stream-count-{tag} 2>/dev/null || echo 0) -gt {age * 5}", timeout=age * 4)
        assert stream_alive(tag), "stream broke: " + client.succeed(f"cat /tmp/stream-error-{tag}")
        assert_fast_path_closed(router)
        assert not alerted(router, sid), "the alert fired before its signature was sent"
        isp.succeed(f"echo {tag} > /tmp/beacon")
        router.wait_until_succeeds(f"grep -q '\"signature_id\":{sid}' /var/log/suricata/eve.json", timeout=30)
        assert_fast_path_closed(router)

    start_all()
    isp.wait_for_unit("stream-server.service")
    for r in [router1, router2]:
        r.wait_for_unit("suricata.service", timeout=180)
        r.wait_until_succeeds("systemctl is-active keepalived.service", timeout=60)

    with subtest("the profile excludes both zones from the flowtable and loads its rules"):
        for r in [router1, router2]:
            r.succeed("test -s /etc/suricata/router-profiles.rules")
            r.succeed("grep -q 'sid:9000001' /etc/suricata/router-profiles.rules")
            r.fail("nft list flowtable inet filter f 2>/dev/null | grep -E 'eth1|eth2'")

    with subtest("reconcile a live flowtable when exclusions change"):
        # Run the alternate generation's helper against the live nftables
        # state. Switching nftables itself could replace that state first.
        empty_unit = "/run/current-system/specialisation/no-flowtable-devices/etc/systemd/system/router-firewall-flowtable.service"
        empty_script = router1.succeed(f"sed -n 's/^ExecStart=//p' {empty_unit}").strip()
        router1.wait_for_unit("router-firewall-flowtable.service")
        router1.succeed("nft list flowtable inet filter f | grep -w eth3")
        router1.succeed(f'"{empty_script}"')
        router1.fail("nft list flowtable inet filter f")
        router1.fail("nft list chain inet filter forward | grep -F 'flow add @f'")

        router1.succeed("""nft 'add flowtable inet filter f { hook ingress priority 0; devices = { eth1, eth3 }; }'
        nft 'insert rule inet filter forward meta l4proto tcp flow add @f comment "router-firewall-flowtable tcp"'
        nft 'insert rule inet filter forward ip protocol udp flow add @f'
        nft 'add rule inet filter forward counter comment "unrelated forward rule"'""")
        router1.succeed("systemctl restart router-firewall-flowtable.service")
        devices = router1.succeed("nft list flowtable inet filter f")
        assert "eth3" in devices and "eth1" not in devices, devices
        rules = router1.succeed("nft list chain inet filter forward")
        assert rules.count("flow add @f") == 2, rules
        assert 'comment "router-firewall-flowtable tcp"' in rules, rules
        assert 'comment "router-firewall-flowtable udp"' in rules, rules
        assert 'comment "unrelated forward rule"' in rules, rules

    with subtest("router1 is MASTER with the WAN lease"):
        wait_role(router1, "master")
        wait_role(router2, "backup")
        router1.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=60)
        client.wait_until_succeeds("ping -c1 -W1 198.51.100.1", timeout=60)

    with subtest("before failover: a signature in a long-lived stream still alerts"):
        client.succeed("systemd-run --unit stream-before python3 ${streamClient} before")
        signature_after_age(router1, "before", 9000001)
        # router2 forwards nothing yet, so it must not have seen the flow.
        assert not alerted(router2, 9000001), "the BACKUP alerted on traffic it never forwarded"

    with subtest("MASTER power loss: router2 takes over"):
        router1.crash()
        wait_role(router2, "master", timeout=30)
        router2.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=60)
        client.wait_until_succeeds("ping -c1 -W1 198.51.100.1", timeout=60)

    with subtest("after failover: a signature in a long-lived stream still alerts on router2"):
        client.succeed("systemd-run --unit stream-after python3 ${streamClient} after")
        signature_after_age(router2, "after", 9000002)
  '';
}
