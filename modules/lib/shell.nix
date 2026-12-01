/**
  Shell script builders that run `shellcheck` at build time.

  Import with `import ./lib/shell.nix { inherit pkgs lib; }`.

  Modules generate many small Bash scripts for systemd units and keepalived
  hooks. `pkgs.writeShellScript` only runs `bash -n` on them, so quoting
  mistakes and typos in variable names reach the router unnoticed. These
  builders produce the same single executable file (a store path usable as
  `"${script}"` and readable with `builtins.readFile`), and also fail the
  build on any `shellcheck` finding outside the exclusions below.

  # Findings skipped everywhere

  Some findings depend on the configuration a script is generated from, not
  on its code, so a test configuration can pass while a user's fails to
  build. These are skipped in every script (`templatingExclusions`):

  - SC2043: a loop over a Nix-generated list with one item.
  - SC2050, SC2194: a condition Nix rendered as a constant (`if true`).
  - SC2157, SC2193: a test on a string Nix rendered as a literal
    (`[ -n "" ]`).
  - SC2034, SC2329: a variable or helper function that this configuration's
    generated code does not use. Typos still show as SC2154 (used but not
    assigned).

  # Why not `writeShellApplication`

  It builds a directory (`$out/bin/<name>`), so every call site would need
  `lib.getExe`, and it prepends `set -o errexit -o nounset -o pipefail`,
  which changes how existing scripts behave. These builders add no shell
  options: each script keeps the `set` line it has.
*/
{ pkgs, lib }:

let
  templatingExclusions = [
    "SC2034"
    "SC2043"
    "SC2050"
    "SC2157"
    "SC2193"
    "SC2194"
    "SC2329"
  ];

  /**
    Like `pkgs.writeShellScript name text`, plus `shellcheck`, skipping the
    listed checks on top of the templating exclusions.

    # Inputs

    `excludeShellChecks`
    : Shellcheck codes to skip, such as `[ "SC2016" ]`. Prefer fixing the
      script; when a code must stay, say why at the call site.

    `name`
    : Store path name of the script.

    `text`
    : Script body, without a shebang.

    # Example

    ```nix
    writeCheckedShellScriptExcluding [ "SC2016" ] "sync" ''
      # SC2016: the single-quoted $x is for jq, not the shell.
      jq '.x as $x | $x' state.json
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
        ${lib.getExe pkgs.shellcheck-minimal} --shell=bash \
          --exclude=${lib.concatStringsSep "," (templatingExclusions ++ excludeShellChecks)} \
          "$target"
      '';
      meta.mainProgram = name;
    };
in
{
  inherit templatingExclusions writeCheckedShellScriptExcluding;

  /**
    Like `pkgs.writeShellScript name text`, but the build fails on any
    `shellcheck` finding outside the templating exclusions.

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
