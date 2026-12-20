# sandbox/package.nix: the sandbox side.
#
# The sandbox client and command (`vpnwrap-sandbox`), the holder and the child.
# The only input is a wg-quick configuration on fd 3.

{
  pkgs,
  runtimeInputs,
}:

pkgs.runCommand "vpnwrap-sandbox" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
  mkdir -p $out/bin $out/libexec/vpnwrap
  install -m 755 ${./bin/vpnwrap-sandbox} $out/libexec/vpnwrap/vpnwrap-sandbox
  install -m 755 ${./libexec/vpnwrap/namespace} $out/libexec/vpnwrap/namespace
  install -m 755 ${./libexec/vpnwrap/sandbox} $out/libexec/vpnwrap/sandbox
  install -m 644 ${./libexec/vpnwrap/common.sh} $out/libexec/vpnwrap/common.sh
  install -m 644 ${./libexec/vpnwrap/rewrite.sh} $out/libexec/vpnwrap/rewrite.sh
  patchShebangs $out
  makeWrapper ${pkgs.bash}/bin/bash $out/bin/vpnwrap-sandbox \
    --add-flags $out/libexec/vpnwrap/vpnwrap-sandbox \
    --prefix PATH : ${pkgs.lib.makeBinPath runtimeInputs}
''
