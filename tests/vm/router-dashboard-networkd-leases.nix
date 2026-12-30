{
  self,
  lib,
  pkgs,
}:

# router-dhcp runs systemd-networkd's own DHCP server. Its leases are only
# reachable through networkctl, so the DHCP widget, the inventory overlay and
# the Clients page must read them from there, hostname included.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };
  clientMac = "00:11:32:00:00:43";
  staticMac = "00:11:32:00:00:99";
in
mkRouterTest {
  name = "router-dashboard-networkd-leases";

  nodes = {
    router = { pkgs, ... }: {
      imports = [ self.nixosModules.default ];

      virtualisation.vlans = [ 1 2 ];

      systemd.network.enable = true;

      services.router-networking = {
        enable = true;
        wan = {
          device = "eth1";
          mode = "static";
          ipv4Address = "198.51.100.2/24";
          gateway4 = "198.51.100.1";
        };
        routedInterfaces.lan = {
          device = "eth2";
          ipv4Address = "10.0.10.1/24";
          dns = [ "10.0.10.1" ];
        };
      };

      # WHY: the stock NixOS firewall drops DHCP requests on the LAN;
      # router-firewall opens them for its LAN interfaces.
      services.router-firewall = {
        enable = true;
        wanInterfaces = [ "eth1" ];
        lanInterfaces = [ "eth2" ];
      };

      services.router-dhcp = {
        enable = true;
        interfaces.lan = {
          enable = true;
          poolOffset = 50;
          poolSize = 50;
          # Never answers: it must still show as a static lease.
          staticLeases = [ { macAddress = staticMac; address = "10.0.10.20"; } ];
        };
      };

      services.router-dashboard.enable = true;

      environment.systemPackages = [ pkgs.curl ];
    };

    # The node name is the hostname the client sends in its DHCP request.
    netclient = {
      virtualisation.vlans = [ 2 ];
      networking = {
        useNetworkd = true;
        firewall.enable = false;
      };
      systemd.network.networks."10-lan" = {
        matchConfig.Name = "eth1";
        linkConfig.MACAddress = clientMac;
        networkConfig.DHCP = "ipv4";
        dhcpV4Config.SendHostname = true;
      };
    };
  };

  testScript = ''
    import json
    import time

    def api(path):
        return json.loads(router.succeed(f"curl -sf 'http://127.0.0.1:8888{path}'"))

    def wait_for(path, predicate, what, timeout=120):
        deadline = time.time() + timeout
        while True:
            netclient.execute("ping -c 1 -W 1 10.0.10.1")
            data = api(path)
            if predicate(data):
                return data
            if time.time() > deadline:
                raise Exception(f"{path}: timed out waiting for {what}: {json.dumps(data)[:3000]}")
            time.sleep(3)

    start_all()
    router.wait_for_unit("router-dashboard.service")
    router.wait_for_unit("systemd-networkd.service")
    try:
        netclient.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 10.0.10.'", timeout=120)
    except Exception:
        print(router.execute("networkctl status eth2 --no-pager; nft list ruleset | head -60")[1])
        raise
    client_ip = netclient.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1").strip()

    with subtest("the dashboard user can read networkd's leases"):
        router.succeed("runuser -u router-dashboard -- networkctl --json=short | grep -q DHCPServer")

    with subtest("the DHCP widget lists networkd leases with hostnames"):
        def has_client(d):
            return any(l["hardwareAddress"] == "${clientMac}" for l in d.get("leases", []))
        data = wait_for("/api/dhcp/leases", has_client, "the client's lease")
        assert data["available"] and data["provider"] == "networkd", data
        lease = next(l for l in data["leases"] if l["hardwareAddress"] == "${clientMac}")
        assert lease["address"] == client_ip and lease["hostname"] == "netclient", lease
        assert lease["interface"] == "eth2" and not lease["static"] and lease["expire_epoch"] > time.time(), lease
        static = next(l for l in data["leases"] if l["hardwareAddress"] == "${staticMac}")
        assert static["address"] == "10.0.10.20" and static["static"] and static["expire_epoch"] == 0, static
        assert [s["interface"] for s in data["sections"]] == ["eth2"], data

    with subtest("the Clients page names the client from its networkd lease"):
        def named(d):
            entry = next((c for c in d.get("clients", []) if c["mac"] == "${clientMac}"), None)
            return entry is not None and entry["lease"] is not None
        data = wait_for("/api/clients", named, "the client with its lease")
        entry = next(c for c in data["clients"] if c["mac"] == "${clientMac}")
        assert entry["name"] == "netclient" and entry["nameSource"] == "lease", entry
        assert entry["ipv4"] == [client_ip], entry
        # The untaken static lease is configuration, not runtime evidence.
        reserved = next((c for c in data["clients"] if c["mac"] == "${staticMac}"), None)
        assert reserved is None or reserved["lease"] is None, reserved
  '';
}
