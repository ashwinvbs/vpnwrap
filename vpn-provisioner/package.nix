# vpn-provisioner/package.nix: the identity side.
#
# One package: the provisioner service's binary, the provider scripts, and the
# client. The service and its client are one component; enabling the service
# installs the package, and vpnwrap depends on the same package for the client.
# If the service is not enabled, the package is still in vpnwrap's closure and
# the client fails because no provisioner socket answers.

{
  pkgs,
  rustSrc,
}:

let
  # A provider script is a process the provisioner runs: its own closure, so
  # the provisioner's environment is not its business.
  piaProvider = pkgs.writeShellApplication {
    name = "pia";
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gnugrep
      gnused
      jq
    ];
    text = builtins.readFile ./libexec/vpnwrap/providers/pia/provisioner;
  };

  identity = pkgs.rustPlatform.buildRustPackage {
    pname = "vpn-identity";
    version = "0.1.0";
    src = rustSrc;
    cargoLock.lockFile = ../Cargo.lock;
    cargoBuildFlags = [
      "--package"
      "vpn-identity"
    ];
    installPhase = ''
      runHook preInstall
      mkdir -p $out/bin
      for bin in vpn-identity-provisioner vpn-identity-client; do
        install -Dm755 target/${pkgs.stdenv.hostPlatform.rust.rustcTarget}/release/$bin $out/bin/$bin
      done
      runHook postInstall
    '';
  };
in
pkgs.runCommand "vpn-provisioner" { } ''
  mkdir -p $out/bin $out/libexec/vpnwrap/providers/pia
  ln -s ${identity}/bin/vpn-identity-provisioner $out/bin/vpn-identity-provisioner
  ln -s ${identity}/bin/vpn-identity-client $out/bin/vpn-identity-client
  install -m 644 ${./libexec/vpnwrap/providers/pia/ca.rsa.4096.crt} $out/libexec/vpnwrap/providers/pia/ca.rsa.4096.crt
  install -m 755 ${piaProvider}/bin/pia $out/libexec/vpnwrap/providers/pia/provisioner
''
