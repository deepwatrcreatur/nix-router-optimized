{
  self,
  lib,
  pkgs,
}:

# Multi-node VM acceptance test measuring VPN continuity across an ungraceful
# VRRP MASTER power cut (router-m91):
#   - WireGuard peer (`vpnPeer`) connected to the VRRP VIP (10.0.10.1:51820)
#     runs a continuous ping (0.5s interval) across `router1.crash()`; asserts
#     the tunnel recovers on `router2` with bounded packet loss.
#   - Route-based IPsec (`router-ipsec`, strongswan-swanctl in singleActiveUnits)
#     bound to the VRRP VIP (10.0.10.1 <-> 10.0.10.50, XFRM 169.254.10.1/30)
#     re-establishes IKEv2 + Child SA and passes ping on `router2` within a bound.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) isp mkRouter;

  # Test-only keys; real deployments use secret manager paths.
  routerWgPriv = "oDpF5/JzRe116FQcCT2SKxwr5f81zcejTkMN4GjlC00=";
  routerWgPub = "R77vGfTppjMctrz0w/6VoGLsYkmCf4zzybNu58RPnGU=";
  peerWgPriv = "aMBXPuppnQTLAETP1l2ygROvCsMNMhpqZFdeIv1PQkA=";
  peerWgPub = "wgzcvlHCMoMq7jVBuT3527Jx7mNJ25UsfG5DGN5wPiU=";
  ipsecPsk = "vm-test-only-ha-vpn-psk-0123456789";

  vpnRouterModule =
    {
      lanIp,
      peerLanIp,
    }:
    { lib, pkgs, ... }:
    {
      imports = [
        self.nixosModules.router-ipsec
      ];

      environment.etc."wireguard/wg0.key" = {
        text = routerWgPriv;
        mode = "0600";
      };
      environment.etc."ipsec/branch.psk" = {
        text = ipsecPsk;
        mode = "0600";
      };

      networking.wireguard.interfaces.wg0 = {
        ips = [ "10.200.0.1/24" ];
        listenPort = 51820;
        privateKeyFile = "/etc/wireguard/wg0.key";
        peers = [
          {
            publicKey = peerWgPub;
            allowedIPs = [ "10.200.0.2/32" ];
          }
        ];
      };

      services.router-ipsec = {
        enable = true;
        tunnels.branch = {
          ifId = 10;
          address = "169.254.10.1/30";
          local.address = "10.0.10.1";
          remote.address = "10.0.10.50";
          pskFile = "/etc/ipsec/branch.psk";
          initiate = true;
        };
      };

      # Managed by router-ha singleActiveUnits so only the VRRP MASTER initiates IPsec.
      systemd.services.strongswan-swanctl.wantedBy = lib.mkForce [ ];

      services.router-ha = {
        unicastPeers = [ peerLanIp ];
        unicastSrcIp = lanIp;
        singleActiveUnits = [ "strongswan-swanctl.service" ];
      };

      environment.systemPackages = [
        pkgs.strongswan
        pkgs.wireguard-tools
      ];
    };
in
mkRouterTest {
  name = "router-ha-vpn-failover";

  nodes = {
    inherit isp;

    router1 = mkRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
      mgmtAddress = "192.168.100.1/24";
      extraModule = vpnRouterModule {
        lanIp = "10.0.10.2";
        peerLanIp = "10.0.10.3";
      };
    };

    router2 = mkRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
      mgmtAddress = "192.168.100.2/24";
      extraModule = vpnRouterModule {
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
      };
    };

    vpnPeer = { pkgs, ... }: {
      imports = [
        self.nixosModules.router-ipsec
      ];
      virtualisation.vlans = [ 2 ];
      networking = {
        useNetworkd = true;
        useDHCP = false;
        firewall.enable = false;
      };
      systemd.network.networks."10-lan" = {
        matchConfig.Name = "eth1";
        address = [ "10.0.10.50/24" ];
      };

      environment.etc."wireguard/wg0.key" = {
        text = peerWgPriv;
        mode = "0600";
      };
      environment.etc."ipsec/branch.psk" = {
        text = ipsecPsk;
        mode = "0600";
      };

      networking.wireguard.interfaces.wg0 = {
        ips = [ "10.200.0.2/24" ];
        privateKeyFile = "/etc/wireguard/wg0.key";
        peers = [
          {
            publicKey = routerWgPub;
            allowedIPs = [ "10.200.0.1/32" ];
            endpoint = "10.0.10.1:51820";
            persistentKeepalive = 5;
          }
        ];
      };

      services.router-ipsec = {
        enable = true;
        tunnels.branch = {
          ifId = 10;
          address = "169.254.10.2/30";
          local.address = "10.0.10.50";
          remote.address = "10.0.10.1";
          pskFile = "/etc/ipsec/branch.psk";
          initiate = false;
        };
      };

      environment.systemPackages = [
        pkgs.strongswan
        pkgs.wireguard-tools
      ];
    };
  };

  testScript = ''
    import time

    start_all()
    isp.wait_for_unit("dnsmasq.service")
    vpnPeer.wait_for_unit("strongswan-swanctl.service")
    for r in (router1, router2):
        r.wait_until_succeeds("systemctl is-active keepalived.service", timeout=60)

    # Initial steady state: router1 MASTER with both WireGuard and IPsec established.
    router1.wait_until_succeeds("grep -qx master /run/router-ha/role", timeout=60)
    router2.wait_until_succeeds("grep -qx backup /run/router-ha/role", timeout=60)
    vpnPeer.wait_until_succeeds("ping -c1 -W2 10.200.0.1", timeout=30)
    router1.wait_until_succeeds("swanctl --list-sas | grep -q 'branch.*ESTABLISHED'", timeout=60)
    vpnPeer.wait_until_succeeds("ping -c1 -W2 169.254.10.1", timeout=30)

    # Start a continuous 0.5s WireGuard ping from vpnPeer across the MASTER power cut.
    vpnPeer.succeed(
        "rm -f /tmp/wg-ping.log && "
        "systemd-run --unit=wg-ping sh -c 'exec ${pkgs.iputils}/bin/ping -i 0.5 -W 1 -D 10.200.0.1 > /tmp/wg-ping.log 2>&1'"
    )
    vpnPeer.sleep(2)

    # Simulate ungraceful MASTER power cut and time both VPN recoveries.
    t_cut = time.monotonic()
    router1.crash()

    router2.wait_until_succeeds("grep -qx master /run/router-ha/role", timeout=30)
    t_vrrp = time.monotonic() - t_cut

    # IPsec: router2 starts strongswan-swanctl via singleActiveUnits and re-establishes SA.
    router2.wait_until_succeeds("swanctl --list-sas | grep -q 'branch.*ESTABLISHED'", timeout=30)
    vpnPeer.wait_until_succeeds("ping -c1 -W2 169.254.10.1", timeout=30)
    t_ipsec = time.monotonic() - t_cut

    # WireGuard: vpnPeer automatically re-handshakes with router2 on the VIP.
    vpnPeer.wait_until_succeeds("ping -c1 -W2 10.200.0.1", timeout=45)
    t_wg = time.monotonic() - t_cut

    # Let continuous ping collect a few post-recovery replies, then compute loss.
    vpnPeer.sleep(3)
    vpnPeer.succeed("systemctl stop wg-ping || true")
    ping_log = vpnPeer.succeed("cat /tmp/wg-ping.log")
    seqs = []
    for line in ping_log.splitlines():
        if "icmp_seq=" in line and "ttl=" in line.lower():
            for tok in line.split():
                if tok.startswith("icmp_seq="):
                    seqs.append(int(tok.split("=", 1)[1]))
    assert len(seqs) >= 4, f"too few WireGuard ping replies: {seqs}\n{ping_log}"
    max_gap = max((b - a - 1 for a, b in zip(seqs, seqs[1:])), default=0)
    wg_gap_sec = max_gap * 0.5
    print(
        f"MEASURED VPN FAILOVER: vrrp={t_vrrp:.2f}s ipsec={t_ipsec:.2f}s "
        f"wg_probe={t_wg:.2f}s wg_max_lost_packets={max_gap} (~{wg_gap_sec:.1f}s)"
    )

    # Bounded failover assertions.
    assert t_ipsec <= 25.0, f"IPsec recovery exceeded 25s bound: {t_ipsec:.2f}s"
    assert t_wg <= 35.0, f"WireGuard recovery exceeded 35s bound: {t_wg:.2f}s"
    assert max_gap <= 60, f"WireGuard lost too many 0.5s pings during failover: {max_gap}"
  '';
}
