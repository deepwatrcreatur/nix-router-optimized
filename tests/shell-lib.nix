{
  lib,
  pkgs,
}:

# modules/lib/shell.nix: a checked script must fail its build on a shellcheck
# finding, keep the writeShellScript file shape, and honour exclusions.
let
  shellLib = import ../modules/lib/shell.nix { inherit pkgs lib; };
  # SC2086: unquoted expansion.
  badText = ''
    echo $1
  '';
  failure = pkgs.testers.testBuildFailure (shellLib.writeCheckedShellScript "shell-lib-bad" badText);
  excluded = shellLib.writeCheckedShellScriptExcluding [ "SC2086" ] "shell-lib-excluded" badText;
  good = shellLib.writeCheckedShellScript "shell-lib-good" ''
    set -euo pipefail
    echo "$*"
  '';
in
{
  shell-lib-checked-script = pkgs.runCommand "shell-lib-checked-script" { } ''
    grep -q SC2086 ${failure}/testBuildFailure.log
    test -f ${good} && test -x ${good}
    test "$(head -1 ${good})" = "#!${pkgs.runtimeShell}"
    test "$(${good} a b)" = "a b"
    test -x ${excluded}
    touch $out
  '';
}
