{
  self,
  lib,
  pkgs,
}:
let
  mkRouterTest = import ./lib/mk-router-test.nix { inherit pkgs lib self; };
  inherit (import ./lib/ha-pair.nix { inherit self; }) isp mkRouter;
  # SECURITY: exercise the real daemon, but replace public enrollment with
  # an offline probe against its private socket and generated profile.
  offline = pkgs.writeShellApplication {
    name = "opentunnel";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      client=${self.packages.${pkgs.stdenv.hostPlatform.system}.opentunnel}/bin/opentunnel
      case "$1" in
        serve) exec "$client" serve ;;
        up)
          "$client" status > "$XDG_RUNTIME_DIR/status"
          grep -F "Service: running" "$XDG_RUNTIME_DIR/status"
          grep -F webhook "$XDG_RUNTIME_DIR/status"
          mkdir -p "$XDG_DATA_HOME"
          echo started >> "$XDG_DATA_HOME/starts"
          ;;
        *) exit 1 ;;
      esac
    '';
  };
in
mkRouterTest {
  name = "router-opentunnel";
  nodes = {
    inherit isp;
    primary = mkRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
      mgmtAddress = "192.168.100.1/24";
      extraModule = {
        imports = [ self.nixosModules.router-opentunnel ];
        services.router-ha.masterOnlyUnits = [ "router-opentunnel.service" ];
        services.router-opentunnel = {
          enable = true;
          package = offline;
          routes.webhook = {
            enable = true;
            port = 9000;
          };
        };
      };
    };
    standby = mkRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
      mgmtAddress = "192.168.100.2/24";
    };
  };
  testScript = ''
    start_all()
    primary.wait_until_succeeds("grep -qx master /run/router-ha/role")
    standby.wait_until_succeeds("grep -qx backup /run/router-ha/role")
    primary.wait_for_unit("router-opentunnel.service")
    primary.succeed("test -S /run/router-opentunnel/opentunnel/default.sock")
    primary.succeed("systemctl stop keepalived")
    standby.wait_until_succeeds("grep -qx master /run/router-ha/role")
    primary.wait_until_succeeds("test ! -e /run/router-opentunnel")
    primary.fail("systemctl is-active router-opentunnel")
    standby.fail("systemctl is-active router-opentunnel")
    primary.succeed("systemctl start keepalived")
    primary.wait_until_succeeds("grep -qx master /run/router-ha/role")
    standby.wait_until_succeeds("grep -qx backup /run/router-ha/role")
    primary.wait_for_unit("router-opentunnel.service")
    primary.succeed("test $(wc -l < /var/lib/router-opentunnel/data/starts) -ge 2")
  '';
}
