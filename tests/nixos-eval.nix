{
  lib,
  pkgs,
  nixpkgs,
  system,
}:

let
  baseModule = {
    networking.hostName = "router-check";
    system.stateVersion = "25.11";
    nixpkgs.config.allowUnfree = true;

    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    boot.loader.grub.devices = [ "nodev" ];
  };

  mkNixosEvalCheck =
    name: modules:
    let
      toplevel = (nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          baseModule
        ] ++ modules;
      }).config.system.build.toplevel;
    in
    pkgs.runCommand "router-${name}-eval" { } ''
      echo ${lib.escapeShellArg toplevel.drvPath} > "$out"
    '';

  mkNixosEvalFailureCheck =
    name: modules:
    let
      result = builtins.tryEval (
        (nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            baseModule
          ] ++ modules;
        }).config.system.build.toplevel.drvPath
      );
    in
    pkgs.runCommand "router-${name}-eval-fails" { } ''
      if ${if result.success then "true" else "false"}; then
        echo "expected NixOS evaluation for ${lib.escapeShellArg name} to fail, but it succeeded" >&2
        exit 1
      fi

      echo "evaluation failed as expected" > "$out"
    '';

  # Builds the unit files of every systemd unit whose name starts with one of
  # unitPrefixes. A unit file references its scripts, so this builds them
  # too, including their shellcheck (modules/lib/shell.nix); the eval checks
  # above only compute drvPath and never build a script.
  mkNixosUnitsBuildCheck =
    name: unitPrefixes: modules:
    let
      units = (nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          baseModule
        ] ++ modules;
      }).config.systemd.units;
      selected = lib.filterAttrs (unit: _: lib.any (p: lib.hasPrefix p unit) unitPrefixes) units;
    in
    assert lib.assertMsg (selected != { }) "${name}: no systemd unit matches ${toString unitPrefixes}";
    pkgs.linkFarm "router-${name}-units" (
      lib.mapAttrsToList (unit: u: {
        name = unit;
        path = u.unit;
      }) selected
    );
in
{
  inherit mkNixosEvalCheck mkNixosEvalFailureCheck mkNixosUnitsBuildCheck;
}
