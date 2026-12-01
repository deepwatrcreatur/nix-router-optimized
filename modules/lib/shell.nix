/**
  Shell script builders that run `shellcheck` at build time.

  Import with `import ./lib/shell.nix { inherit pkgs lib; }`.

  Modules generate many small Bash scripts for systemd units and keepalived
  hooks. `pkgs.writeShellScript` only runs `bash -n` on them, so quoting
  mistakes and typos in variable names reach the router unnoticed. These
  builders produce the same single executable file (a store path usable as
  `"${script}"` and readable with `builtins.readFile`), and also fail the
  build on any `shellcheck` finding.

  # Why not `writeShellApplication`

  It builds a directory (`$out/bin/<name>`), so every call site would need
  `lib.getExe`, and it prepends `set -o errexit -o nounset -o pipefail`,
  which changes how existing scripts behave. These builders add no shell
  options: each script keeps the `set` line it has.
*/
{ pkgs, lib }:

let
  /**
    Like `pkgs.writeShellScript name text`, plus `shellcheck`, skipping the
    listed checks.

    # Inputs

    `excludeShellChecks`
    : Shellcheck codes to skip, such as `[ "SC2034" ]`. Prefer fixing the
      script; when a code must stay, say why at the call site.

    `name`
    : Store path name of the script.

    `text`
    : Script body, without a shebang.

    # Example

    ```nix
    writeCheckedShellScriptExcluding [ "SC2329" ] "sync" ''
      ${helpers}
      main
    ''
    ```
  */
  writeCheckedShellScriptExcluding =
    excludeShellChecks: name: text:
    pkgs.writeTextFile {
      inherit name;
      executable = true;
      text = ''
        #!${pkgs.runtimeShell}
        ${text}
      '';
      checkPhase = ''
        ${pkgs.stdenv.shellDryRun} "$target"
        ${lib.getExe pkgs.shellcheck-minimal} --shell=bash ${
          lib.optionalString (excludeShellChecks != [ ])
            "--exclude=${lib.concatStringsSep "," excludeShellChecks}"
        } "$target"
      '';
      meta.mainProgram = name;
    };
in
{
  inherit writeCheckedShellScriptExcluding;

  /**
    Like `pkgs.writeShellScript name text`, but the build fails on any
    `shellcheck` finding.

    # Example

    ```nix
    writeCheckedShellScript "mark-master" ''
      set -euo pipefail
      echo master > /run/role
    ''
    ```
  */
  writeCheckedShellScript = writeCheckedShellScriptExcluding [ ];
}
