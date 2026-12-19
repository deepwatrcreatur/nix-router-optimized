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

  # The evaluated `config` of a check system, for checks that must build or
  # inspect a generated file rather than only compute drvPath.
  mkNixosConfig =
    modules:
    (nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        baseModule
      ] ++ modules;
    }).config;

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

  # Like mkNixosEvalFailureCheck, but passes only when a failing assertion's
  # message contains `needle`; any other failure, including a broken test
  # configuration, fails the check and prints what did fail.
  mkNixosAssertionFailureCheck =
    name: needle: modules:
    let
      config = (nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          baseModule
        ] ++ modules;
      }).config;
      failed = map (a: a.message) (lib.filter (a: !a.assertion) config.assertions);
      matched = lib.any (lib.hasInfix needle) failed;
    in
    pkgs.runCommand "router-${name}-assertion-fails" { } (
      if matched then
        ''echo "assertion failed as expected" > "$out"''
      else
        ''
          echo ${lib.escapeShellArg "expected a failing assertion containing: ${needle}"} >&2
          echo ${lib.escapeShellArg "failing assertions: ${builtins.toJSON failed}"} >&2
          exit 1
        ''
    );
in
{
  inherit mkNixosConfig mkNixosEvalCheck mkNixosEvalFailureCheck mkNixosAssertionFailureCheck mkNixosUnitsBuildCheck;
}
