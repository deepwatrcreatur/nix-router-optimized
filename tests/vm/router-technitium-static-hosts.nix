{
  self,
  lib,
  pkgs,
}:

# technitium-sync-static-hosts against a real Technitium: a name that changes
# type between rebuilds (a host's A record becomes another host's alias, and
# back) must sync, because Technitium refuses a CNAME beside any other
# record even with overwrite=true. Stale records are pruned before the adds.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  zone = "home.example";
in
mkRouterTest {
  name = "router-technitium-static-hosts";

  nodes.router =
    { lib, pkgs, ... }:
    {
      imports = [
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

      # Test-only secret; real deployments use agenix or another secret store.
      environment.etc."test-secrets/technitium-admin".text = "vm-test-admin";
      age.secrets.technitium-admin-password.path = "/etc/test-secrets/technitium-admin";

      # GOTCHA: resolved's stub listener holds port 53, which Technitium
      # needs on every address.
      services.resolved.enable = lib.mkForce false;

      services.router-technitium = {
        enable = true;
        bootstrapPasswordSecretName = "technitium-admin-password";
        enableBlockLists = false;
      };

      # `old` is a host with its own address; `new` is another host.
      services.router.dnsZones.${zone} = {
        nameserverIP = "10.0.10.1";
        staticHosts = {
          old.ipAddress = "10.0.10.5";
          new.ipAddress = "10.0.10.6";
        };
      };

      # The rebuild under test: `old` retires and its name becomes an alias.
      specialisation.aliased.configuration.services.router.dnsZones.${zone}.staticHosts = lib.mkForce {
        new = {
          ipAddress = "10.0.10.6";
          aliases = [ "old" ];
        };
      };

      environment.systemPackages = [
        pkgs.dnsutils
        pkgs.curl
      ];
    };

  testScript = ''
    ZONE = "${zone}"

    def records(name):
        """Answer records for name as (type, data) pairs, from the local server."""
        out = router.succeed(f"dig +noall +answer @127.0.0.1 {name}.{ZONE} ANY")
        pairs = set()
        for line in out.splitlines():
            fields = line.split()
            if len(fields) >= 5 and fields[0].rstrip(".") == f"{name}.{ZONE}":
                pairs.add((fields[3], fields[4].rstrip(".")))
        return pairs

    def sync():
        router.succeed("systemctl restart technitium-sync-static-hosts.service")
        router.succeed("journalctl -b --no-pager -u technitium-sync-static-hosts | grep -q 'Static DNS records synchronized'")

    def switch(path):
        router.succeed(f"{path}/bin/switch-to-configuration test")
        sync()

    router.wait_for_unit("technitium-sync-static-hosts.service")
    base = router.succeed("readlink -f /run/current-system").strip()
    aliased = router.succeed("readlink -f /run/current-system/specialisation/aliased").strip()

    with subtest("first sync writes the A records"):
        sync()
        assert records("old") == {("A", "10.0.10.5")}, records("old")
        assert records("new") == {("A", "10.0.10.6")}, records("new")

    with subtest("A record becomes an alias"):
        switch(aliased)
        assert ("CNAME", f"new.{ZONE}") in records("old"), records("old")
        assert not any(t == "A" and d == "10.0.10.5" for t, d in records("old")), records("old")
        router.succeed("grep -q '\"CNAME\"' /var/lib/technitium-sync-static-hosts/managed-records.json")

    with subtest("alias becomes an A record again"):
        switch(base)
        assert records("old") == {("A", "10.0.10.5")}, records("old")
        router.succeed("! grep -q '\"CNAME\"' /var/lib/technitium-sync-static-hosts/managed-records.json")
  '';
}
