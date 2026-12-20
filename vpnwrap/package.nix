# vpnwrap/package.nix: the command.
#
# A wrapper around the script, putting the provisioner's client and the sandbox
# command on PATH. The sandbox command carries its own tools; the CLI itself
# needs only `setpriv` and the two commands. The packages it depends on are its
# inputs, so installing this command pulls in the provisioner and the sandbox.

{
  pkgs,
  provisioner,
  sandbox,
  runtimeInputs,
}:

pkgs.runCommand "vpnwrap-0.1.0" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
  mkdir -p $out/bin
  makeWrapper ${pkgs.bash}/bin/bash $out/bin/vpnwrap \
    --add-flags ${./bin/vpnwrap} \
    --prefix PATH : ${
      pkgs.lib.makeBinPath (
        runtimeInputs
        ++ [
          provisioner
          sandbox
        ]
      )
    }
''
