{
  self,
  lib,
  pkgs,
}:

# Kea DHCPv4 with D2 registers a client's lease in Technitium through
# services.router-technitium.rfc2136, then the client releases it (lease
# expiry takes the same D2 removal path). The A, PTR and DHCID records must
# all go. Under the old default update policy (no ANY type)
# Technitium refused D2's type-ANY deletes and the PTR and DHCID stayed.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  zone = "home.example";
  revZone = "10.0.10.in-addr.arpa";

in
mkRouterTest {
  name = "router-technitium-ddns";

  nodes = {
    router =
      { pkgs, lib, ... }:
      {
        imports = [
          self.nixosModules.router-kea
          self.nixosModules.router-technitium
          # Minimal stand-in for agenix: router-technitium reads
          # age.secrets.<name>.path.
          {
            options.age.secrets = lib.mkOption {
              type = lib.types.attrsOf (lib.types.submodule { options.path = lib.mkOption { type = lib.types.str; }; });
              default = { };
            };
          }
        ];

        virtualisation.memorySize = 2048;
        # WHY: Technitium (.NET) can take minutes to start on two loaded vCPUs.
        virtualisation.cores = 4;
        virtualisation.vlans = [ 1 ];
        networking = {
          useNetworkd = true;
          firewall.enable = false;
        };
        systemd.network.networks."10-lan" = {
          matchConfig.Name = "eth1";
          address = [ "10.0.10.1/24" ];
        };

        # Test-only secrets; the TSIG secret is base64 of a fixed test string.
        environment.etc = {
          "test-secrets/technitium-admin".text = "vm-test-admin";
          "test-secrets/kea-ddns".text = "dm0tdGVzdC1rZWEtZGRucy1rZXk=";
        };
        age.secrets.technitium-admin-password.path = "/etc/test-secrets/technitium-admin";

        # GOTCHA: resolved's stub listener holds port 53, which Technitium
        # needs on every address.
        services.resolved.enable = lib.mkForce false;

        services.router-technitium = {
          enable = true;
          bootstrapPasswordSecretName = "technitium-admin-password";
          enableBlockLists = false;
          rfc2136 = {
            enable = true;
            tsigKeyFile = "/etc/test-secrets/kea-ddns";
            zones = [
              { name = zone; }
              { name = revZone; }
            ];
          };
        };
        # WHY: the test script creates both zones first; RFC2136 options can
        # only be set on an existing zone.
        systemd.services.technitium-enable-rfc2136.wantedBy = lib.mkForce [ ];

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
          };
          ddns = {
            enable = true;
            tsigKeyFile = "/etc/test-secrets/kea-ddns";
            forwardZone = zone;
            reverseZone = revZone;
          };
        };

        environment.systemPackages = [
          pkgs.dnsutils
          pkgs.curl
          pkgs.socat
        ];
      };

    client =
      { pkgs, ... }:
      {
        virtualisation.vlans = [ 1 ];
        networking = {
          useDHCP = false;
          firewall.enable = false;
        };
        # dhcpcd's privilege-separation user, normally made by its module.
        users.users.dhcpcd = {
          isSystemUser = true;
          group = "dhcpcd";
        };
        users.groups.dhcpcd = { };
        environment.systemPackages = [ pkgs.dhcpcd ];
      };
  };

  testScript = ''
    import json

    ZONE = "${zone}"
    REV = "${revZone}"
    NAME = f"ddclient.{ZONE}"
    TOKEN = "/var/lib/private/technitium-dns-server/nix-router-api-token"

    def api(path, **params):
        args = " ".join(f"--data-urlencode {k}={v}" for k, v in params.items())
        out = router.succeed(
            f"curl -fsS -G --data-urlencode token=$(cat {TOKEN}) {args} http://127.0.0.1:5380/api/{path}"
        )
        resp = json.loads(out)
        # Technitium reports errors with HTTP 200.
        assert resp.get("status") == "ok", f"{path}: {resp}"
        return resp["response"]

    def kea(command, **arguments):
        msg = {"command": command, "arguments": arguments}
        return json.loads(router.succeed(f"echo '{json.dumps(msg)}' | socat - UNIX-CONNECT:/run/kea/dhcp4.sock"))

    def dig(name, rtype):
        return router.succeed(f"dig +short @127.0.0.1 {name} {rtype}").strip()

    def rev_name(ip):
        return ".".join(reversed(ip.split("."))) + ".in-addr.arpa"

    start_all()
    router.wait_for_unit("technitium-bootstrap-api-token.service", timeout=300)
    router.wait_for_unit("kea-dhcp4-server.service")
    router.wait_for_unit("kea-dhcp-ddns-server.service")

    with subtest("zones exist and accept D2's key"):
        for z in (ZONE, REV):
            api("zones/create", zone=z, type="Primary")
        router.succeed("systemctl start technitium-enable-rfc2136.service")
        policies = api("zones/options/get", zone=ZONE)["updateSecurityPolicies"]
        router.log(f"policies: {policies}")

    with subtest("a lease registers A, PTR and DHCID"):
        client.succeed("ip link set dev eth1 up")
        # -w: wait for the lease, then keep running so -k can release it.
        client.succeed("dhcpcd -f /dev/null -4 -w -t 30 -h ddclient eth1")
        # The test driver also puts a 192.168.1.x address on eth1.
        ip = client.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1 | grep '^10\\.0\\.10\\.'").strip()
        assert ip.startswith("10.0.10."), ip
        router.wait_until_succeeds(f"dig +short @127.0.0.1 {NAME} A | grep -qx {ip}", timeout=60)
        router.wait_until_succeeds(f"dig +short @127.0.0.1 -x {ip} | grep -qx {NAME}.", timeout=60)
        assert dig(NAME, "DHCID"), "no forward DHCID"
        assert dig(rev_name(ip), "DHCID"), "no reverse DHCID"

    with subtest("releasing the lease removes A, PTR and DHCID"):
        client.succeed("pgrep -x dhcpcd")
        client.succeed("dhcpcd -f /dev/null -4 -k eth1")
        router.wait_until_succeeds("journalctl --no-pager -u kea-dhcp4-server | grep -q DHCP4_RELEASE", timeout=30)
        try:
            router.wait_until_succeeds(
                f"[ -z \"$(dig +short @127.0.0.1 {NAME} ANY)\" ] && [ -z \"$(dig +short @127.0.0.1 {rev_name(ip)} ANY)\" ]",
                timeout=60,
            )
        except Exception:
            print(router.succeed("journalctl --no-pager -u kea-dhcp-ddns-server | tail -30"))
            print(router.succeed("grep -rh 'refused a zone UPDATE' /var/log/private/technitium /var/lib/private/technitium-dns-server/logs 2>/dev/null | tail -5 || true"))
            raise
        router.fail("journalctl --no-pager -u kea-dhcp-ddns-server | grep -q DHCP_DDNS_REMOVE_FAILED")
  '';
}
