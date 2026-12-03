{
  self,
  lib,
  pkgs,
}:

# Multi-node VM acceptance test for `routerctl ha --pair --json` (router-8gk).
# Runs two VRRP HA routers with conntrackd sync, Kea DHCPv4 HA, and Technitium
# zoneReplication.ha, then injects the three required failure mutations:
#   1. conntrackd stopped on BACKUP -> conntrack_stale
#   2. Kea partner stopped on BACKUP -> kea_partner_down
#   3. Technitium zone serial ahead on MASTER while BACKUP sync is stopped -> dns_lag
# Asserts maintenance readiness never feeds VRRP election.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) isp mkRouter;

  zone = "home.example";

  pairServicesModule =
    {
      name,
      peerName,
      keaRole,
      lanIp,
      peerLanIp,
      syncLocalIp,
      syncPeerIp,
    }:
    { pkgs, lib, ... }:
    {
      imports = [
        self.nixosModules.router-kea
        self.nixosModules.router-technitium
        {
          options.age.secrets = lib.mkOption {
            type = lib.types.attrsOf (lib.types.submodule { options.path = lib.mkOption { type = lib.types.str; }; });
            default = { };
          };
        }
      ];

      virtualisation.memorySize = 2048;
      system.configurationRevision = "test-rev-1";

      services.router-ha = {
        unicastPeers = [ peerLanIp ];
        unicastSrcIp = lanIp;
        conntrackSync = {
          enable = true;
          interface = "eth3";
          localAddress = syncLocalIp;
          peerAddress = syncPeerIp;
        };
      };

      services.router-kea = {
        enable = true;
        exporter.enable = false;
        dhcp4 = {
          interfaces = [ "eth1" ];
          subnet = "10.0.10.0/24";
          gatewayAddress = "10.0.10.1";
          poolRanges = [
            {
              start = "10.0.10.100";
              end = "10.0.10.199";
            }
          ];
          ha = {
            enable = true;
            thisServerName = name;
            peerName = peerName;
            mode = "hot-standby";
            role = keaRole;
            localAddress = lanIp;
            peerAddress = peerLanIp;
          };
        };
      };

      environment.etc = {
        "test-secrets/technitium-admin".text = "vm-test-admin";
        "test-secrets/zone-transfer".text = "dm0tdGVzdC16b25lLXRyYW5zZmVyLWtleQ==";
      };
      age.secrets.technitium-admin-password.path = "/etc/test-secrets/technitium-admin";

      services.resolved.enable = lib.mkForce false;
      services.router-technitium = {
        enable = true;
        bootstrapPasswordSecretName = "technitium-admin-password";
        enableBlockLists = false;
        zoneReplication = {
          tsigKeyFile = "/etc/test-secrets/zone-transfer";
          secondary = {
            zones = [ { name = zone; } ];
            primaryAddresses = [ "10.0.10.1" ];
          };
          ha = {
            enable = true;
            peers = [ peerLanIp ];
          };
        };
      };

      services.router.dnsZones.${zone} = {
        nameserverIP = "10.0.10.1";
        staticHosts.gw.ipAddress = "10.0.10.1";
      };

      environment.systemPackages = [
        pkgs.curl
        pkgs.dnsutils
        pkgs.nftables
        self.packages.${pkgs.stdenv.hostPlatform.system}.routerctl
      ];
    };
in
mkRouterTest {
  name = "router-ha-pair-readiness";

  nodes = {
    inherit isp;

    router1 = mkRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
      mgmtAddress = "192.168.100.2/24";
      extraModule = pairServicesModule {
        name = "router1";
        peerName = "router2";
        keaRole = "primary";
        lanIp = "10.0.10.2";
        peerLanIp = "10.0.10.3";
        syncLocalIp = "192.168.100.2";
        syncPeerIp = "192.168.100.3";
      };
    };

    router2 = mkRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
      mgmtAddress = "192.168.100.3/24";
      extraModule = pairServicesModule {
        name = "router2";
        peerName = "router1";
        keaRole = "secondary";
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        syncLocalIp = "192.168.100.3";
        syncPeerIp = "192.168.100.2";
      };
    };
  };

  testScript = ''
    import json
    import urllib.parse

    def ha_pair(node):
        return json.loads(node.succeed("routerctl ha --pair --json"))

    def wait_ready(node, timeout=120):
        last = {}
        def check(_):
            nonlocal last
            last = ha_pair(node)
            return last["ready"] is True
        with node.nested("wait for pair readiness"):
            try:
                retry(check, timeout)
            except Exception:
                print(f"wait_ready failed; last snapshot: {json.dumps(last, indent=2)}")
                raise
        return last

    def wait_reason(node, code, timeout=90):
        last = {}
        def check(_):
            nonlocal last
            last = ha_pair(node)
            return (last["ready"] is False) and (code in last["reasons"])
        with node.nested(f"wait for readiness failure {code}"):
            try:
                retry(check, timeout)
            except Exception:
                print(f"wait_reason({code}) failed; last snapshot: {json.dumps(last, indent=2)}")
                raise
        return last

    start_all()
    isp.wait_for_unit("network-online.target")
    for r in (router1, router2):
        r.wait_for_unit("keepalived.service")
        r.wait_for_unit("conntrackd.service")
        r.wait_for_unit("kea-dhcp4-server.service")
        r.wait_for_unit("technitium-dns-server.service")
        r.wait_for_unit("router-ha-pair-status.service")

    with subtest("steady state: pair is ready and reports all fields without leaking secrets"):
        data = wait_ready(router1, timeout=150)
        assert data["schema_version"] == 1
        assert data["peer_reachable"] is True
        assert data["local"]["vrrp"]["role"] == "master", data["local"]["vrrp"]
        assert data["local"]["vrrp"]["priority"] == 100, data["local"]["vrrp"]
        assert data["peer"]["vrrp"]["role"] == "backup", data["peer"]["vrrp"]
        assert data["peer"]["vrrp"]["priority"] == 50, data["peer"]["vrrp"]
        assert data["local"]["generation"] and data["peer"]["generation"]
        assert data["local"]["vrrp"]["wan_health_pinned"] is False
        assert data["peer"]["vrrp"]["wan_health_pinned"] is False
        assert data["local"]["conntrack"]["available"] is True
        assert data["peer"]["conntrack"]["available"] is True
        assert data["local"]["kea_ha"]["state"] == "hot-standby"
        assert data["peer"]["kea_ha"]["state"] == "hot-standby"
        assert len(data["local"].get("policy_fingerprint") or "") == 64
        assert data["local"]["policy_fingerprint"] == data["peer"]["policy_fingerprint"]
        assert data["local"]["configuration_revision"] == "test-rev-1"
        assert data["peer"]["configuration_revision"] == "test-rev-1"
        assert data["skew"]["detected"] is False, data["skew"]
        assert data["skew"]["generation_mismatch"] is False, data["skew"]
        assert data["skew"]["policy_mismatch"] is False, data["skew"]

        raw = router1.succeed("routerctl ha --pair --json")
        token = router1.succeed("cat /var/lib/private/technitium-dns-server/nix-router-api-token").strip()
        assert token not in raw, "routerctl ha --pair leaked Technitium API token"
        router1.succeed("routerctl ha --pair")

    with subtest("pair skew: policy_fingerprint and revision mismatch are visible without blocking readiness"):
        # Bind-mount a modified pair.json on router2 simulating a rolling upgrade skew.
        router2.succeed(
            "jq '.policy_fingerprint = \"0000000000000000000000000000000000000000000000000000000000000000\""
            " | .configuration_revision = \"test-rev-2\"'"
            " /etc/router-ha/pair.json > /tmp/skewed-pair.json"
            " && mount --bind /tmp/skewed-pair.json /etc/router-ha/pair.json"
        )
        # Wait past the 1.5s pair-status TTL cache so router1 observes the skewed pair metadata.
        router1.wait_until_succeeds(
            "routerctl ha --pair --json | jq -e '.ready == true and .skew.detected == true and .skew.policy_mismatch == true and .skew.generation_mismatch == true'",
            timeout=15,
        )
        human = router1.succeed("routerctl ha --pair")
        assert "policy" in human and "generation" in human and "mismatch" in human, human
        router2.succeed("umount /etc/router-ha/pair.json && rm -f /tmp/skewed-pair.json")
        router1.wait_until_succeeds(
            "routerctl ha --pair --json | jq -e '.ready == true and .skew.detected == false and .skew.policy_mismatch == false and .skew.generation_mismatch == false'",
            timeout=15,
        )

    with subtest("mutation 1: conntrackd stopped on BACKUP -> conntrack_stale"):
        router2.succeed("systemctl stop conntrackd.service")
        bad = wait_reason(router1, "conntrack_stale", timeout=30)
        # INVARIANT: readiness never feeds VRRP election.
        assert bad["local"]["vrrp"]["role"] == "master"
        assert bad["peer"]["vrrp"]["role"] == "backup"
        router2.succeed("systemctl start conntrackd.service")
        wait_ready(router1, timeout=60)

    with subtest("mutation 2: Kea partner unreachable -> kea_partner_down"):
        router2.succeed("systemctl stop kea-dhcp4-server.service")
        bad = wait_reason(router1, "kea_partner_down", timeout=60)
        assert bad["local"]["vrrp"]["role"] == "master"
        assert bad["peer"]["vrrp"]["role"] == "backup"
        router2.succeed("systemctl start kea-dhcp4-server.service")
        wait_ready(router1, timeout=90)

    with subtest("mutation 3: zone serial behind on BACKUP -> dns_lag"):
        # Block DNS NOTIFY/AXFR (port 53) on BACKUP while leaving VRRP, Kea HA,
        # and router-ha-pair-status untouched, then advance MASTER's SOA serial.
        router2.succeed(
            "nft add table inet test_dns_lag"
            " && nft 'add chain inet test_dns_lag input { type filter hook input priority -10; policy accept; }'"
            " && nft 'add chain inet test_dns_lag output { type filter hook output priority -10; policy accept; }'"
            " && nft 'add rule inet test_dns_lag input udp dport 53 drop'"
            " && nft 'add rule inet test_dns_lag input tcp dport 53 drop'"
            " && nft 'add rule inet test_dns_lag output udp dport 53 drop'"
            " && nft 'add rule inet test_dns_lag output tcp dport 53 drop'"
        )
        token = router1.succeed("cat /var/lib/private/technitium-dns-server/nix-router-api-token").strip()
        q = urllib.parse.urlencode({
            "token": token,
            "domain": "lagcheck.${zone}",
            "zone": "${zone}",
            "type": "A",
            "ipAddress": "10.0.10.222",
        })
        resp = json.loads(router1.succeed(f"curl -fsS 'http://127.0.0.1:5380/api/zones/records/add?{q}'"))
        assert resp.get("status") == "ok", f"add record failed: {resp}"
        bad = wait_reason(router1, "dns_lag", timeout=30)
        assert bad["local"]["vrrp"]["role"] == "master"
        assert bad["peer"]["vrrp"]["role"] == "backup"
  '';
}
