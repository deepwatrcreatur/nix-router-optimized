{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
}:
let
  releases = {
    x86_64-linux = {
      arch = "x64";
      sha256 = "d25186660cd4ea9817b873aae6702104add157ddc2894cb2e2b266d441d7cc90";
    };
    aarch64-linux = {
      arch = "arm64";
      sha256 = "c689b775740166633172ce677eac42d933a01628fcd25e2f50c59bb6665cc670";
    };
  };
  release = releases.${stdenv.hostPlatform.system};
in
stdenv.mkDerivation rec {
  pname = "opentunnel";
  version = "0.7.0";
  src = fetchurl {
    url = "https://github.com/anomalyco/opentunnel/releases/download/v${version}/opentunnel-linux-${release.arch}.tar.gz";
    inherit (release) sha256;
  };
  sourceRoot = ".";
  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];
  dontStrip = true;
  installPhase = "install -Dm755 opentunnel $out/bin/opentunnel";
  doInstallCheck = stdenv.buildPlatform.canExecute stdenv.hostPlatform;
  installCheckPhase = "$out/bin/opentunnel --help | grep -q serve";
  meta = {
    mainProgram = "opentunnel";
    platforms = builtins.attrNames releases;
    homepage = "https://github.com/anomalyco/opentunnel";
  };
}
