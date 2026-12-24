{
  self,
  eval,
  pkgs,
}:
let
  base = [
    self.nixosModules.router-opentunnel
    self.nixosModules.router-tunnels
    self.nixosModules.router-cloudflare-tunnel
  ];
  off = eval.mkNixosConfig base;
  acceptsLabel =
    label:
    (builtins.tryEval
      (eval.mkNixosConfig (
        base
        ++ [
          { services.router-opentunnel.hostname = "${label}.opentunnel.xyz"; }
        ]
      )).services.router-opentunnel.hostname
    ).success;
  maxLabel = builtins.concatStringsSep "" (builtins.genList (_: "a") 63);
  rejected =
    name: routes:
    eval.mkNixosEvalFailureCheck "opentunnel-${name}" (
      base
      ++ [
        {
          services.router-opentunnel = {
            enable = true;
            inherit routes;
          };
        }
      ]
    );
  inactive = rejected "inactive" { webhook.port = 9000; };
  invalid = rejected "invalid-label" {
    "bad.name" = {
      enable = true;
      port = 9000;
    };
  };
  modules = base ++ [
    {
      services.router-opentunnel = {
        enable = true;
        hostname = "example.opentunnel.xyz";
        routes.webhook = {
          enable = true;
          port = 9000;
        };
        routes.inactive.port = 8080;
      };
    }
  ];
  cfg = eval.mkNixosConfig modules;
  backup = eval.mkNixosConfig (
    modules
    ++ [
      self.nixosModules.router-networking
      self.nixosModules.router-ha
      {
        services.router-networking = {
          enable = true;
          wan.device = "wan0";
          routedInterfaces.lan = {
            device = "lan0";
            ipv4Address = "10.10.10.3/24";
          };
        };
        services.router-ha = {
          enable = true;
          role = "backup";
          vrrpPasswordFile = "/run/keys/vrrp-password";
          virtualIp = "10.10.10.1/24";
          vrrpInterface = "lan0";
          masterOnlyUnits = [ "router-opentunnel.service" ];
        };
      }
    ]
  );
  unit = cfg.systemd.services.router-opentunnel;
  entries = cfg.services.router-tunnels.tunnels;
in
assert !(off.systemd.services ? router-opentunnel);
assert acceptsLabel maxLabel;
assert !(acceptsLabel "${maxLabel}a");
assert !(acceptsLabel "-route");
assert !(acceptsLabel "route-");
assert cfg.networking.firewall.allowedTCPPorts == off.networking.firewall.allowedTCPPorts;
assert unit.serviceConfig.DynamicUser;
assert backup.systemd.services.router-opentunnel.wantedBy == [ ];
assert builtins.elem "router-opentunnel.service" backup.services.router-ha.singleActiveUnits;
assert cfg.services.router-tunnels.enable && builtins.length entries == 1;
assert (builtins.head entries).publicUrl == "https://webhook.example.opentunnel.xyz";
assert (builtins.head entries).provider == "opentunnel";
pkgs.runCommand "router-opentunnel-eval" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
  echo ${(eval.mkNixosEvalCheck "opentunnel" modules)} > "$out"
  test -s ${inactive}
  test -s ${invalid}
  bash -n ${pkgs.writeText "post-start" unit.postStart}
  shellcheck -s bash ${pkgs.writeText "post-start" unit.postStart}
  set -- ${unit.serviceConfig.ExecStartPre}
  grep -F '127.0.0.1:9000' "$3"
  if grep -F inactive "$3"; then exit 1; fi

  # SECURITY: empty identity and no up command keep this check offline.
  export HOME="$TMPDIR/home" XDG_RUNTIME_DIR="$TMPDIR/run"
  export XDG_CONFIG_HOME="$HOME/config" XDG_DATA_HOME="$HOME/data" XDG_STATE_HOME="$HOME/state"
  mkdir -m700 "$HOME" "$XDG_RUNTIME_DIR"
  install -Dm600 "$3" "$XDG_CONFIG_HOME/opentunnel/default.toml"
  client=${cfg.services.router-opentunnel.package}/bin/opentunnel
  "$client" serve &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true' EXIT
  for _ in {1..100}; do
    test -S "$XDG_RUNTIME_DIR/opentunnel/default.sock" && break
    sleep 0.1
  done
  "$client" status > status
  grep -F "Service: running" status
  grep -F webhook status
  kill "$pid"
  wait "$pid"
  trap - EXIT
''
