{
  description = "vpnwrap — run a command inside a WireGuard-only network namespace";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      # Everything that can change the identity crate's build or its tests.
      # Doc edits must not rebuild it; the provider script is a test input.
      rustSrc = nixpkgs.lib.cleanSourceWith {
        src = ./.;
        filter =
          path: _type:
          let
            root = toString ./.;
            rel = nixpkgs.lib.removePrefix (root + "/") (toString path);
          in
          rel == root
          || rel == "Cargo.toml"
          || rel == "Cargo.lock"
          || rel == "crates"
          || nixpkgs.lib.hasPrefix "crates/" rel
          || rel == "libexec"
          || nixpkgs.lib.hasPrefix "libexec/" rel;
      };

      # The shell tree: the product, and the only thing shellcheck needs.
      shellSrc = nixpkgs.lib.cleanSourceWith {
        src = ./.;
        filter =
          path: _type:
          let
            root = toString ./.;
            rel = nixpkgs.lib.removePrefix (root + "/") (toString path);
          in
          rel == root
          || rel == "bin"
          || nixpkgs.lib.hasPrefix "bin/" rel
          || rel == "libexec"
          || nixpkgs.lib.hasPrefix "libexec/" rel;
      };

      # The sandbox test is live: its tunnel is the endpoint in
      # nix/tests/providers/testvpn.conf, so the guest needs internet. A Nix
      # build is sandboxed and QEMU's user-mode network has nothing to forward
      # to from inside one, so the test is not a check: it is an app that runs
      # the driver as a user process, after building it sandboxed.
      sandboxTest =
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        import ./nix/tests/sandbox.nix {
          inherit pkgs;
          vpnwrap = self.packages.${system}.default;
          testScript = builtins.readFile ./nix/tests/sandbox.py;
        };

      # The tools the shell tree runs. The CLI's wrapper puts them on PATH and
      # the scripts it starts inherit it, so a unit needs no PATH of its own.
      runtimeInputs =
        pkgs: with pkgs; [
          bash
          coreutils
          curl
          gawk
          glibc
          gnugrep
          gnused
          iproute2
          nftables
          procps
          slirp4netns
          util-linux
          wireguard-tools
        ];
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };

          # A provider script is a process the provisioner runs: its own
          # closure, so the provisioner's environment is not its business.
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
            text = builtins.readFile ./libexec/vpnwrap/providers/pia;
          };

          # The shell tree, installed with its own layout so the CLI finds
          # common.sh and the provider script where it expects them.
          shell = pkgs.runCommand "vpnwrap-shell" { } ''
            mkdir -p $out/libexec/vpnwrap/providers $out/libexec/vpnwrap/certs
            install -m 755 ${./bin/vpnwrap} $out/libexec/vpnwrap/vpnwrap
            install -m 755 ${./libexec/vpnwrap/namespace} $out/libexec/vpnwrap/namespace
            install -m 755 ${./libexec/vpnwrap/sandbox} $out/libexec/vpnwrap/sandbox
            install -m 644 ${./libexec/vpnwrap/common.sh} $out/libexec/vpnwrap/common.sh
            install -m 644 ${./libexec/vpnwrap/certs/ca.rsa.4096.crt} $out/libexec/vpnwrap/certs/ca.rsa.4096.crt
            install -m 755 ${piaProvider}/bin/pia $out/libexec/vpnwrap/providers/pia
            patchShebangs $out
          '';

          identity = pkgs.rustPlatform.buildRustPackage {
            pname = "vpn-identity";
            version = "0.1.0";
            src = rustSrc;
            cargoLock.lockFile = ./Cargo.lock;
            cargoBuildFlags = [
              "--package"
              "vpn-identity"
            ];
            # The crate's tests drive the provider script, which needs curl
            # and jq at run time.
            nativeBuildInputs = with pkgs; [
              curl
              jq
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
        {
          default = pkgs.runCommand "vpnwrap-0.1.0" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
            mkdir -p $out/bin
            makeWrapper ${pkgs.bash}/bin/bash $out/bin/vpnwrap \
              --add-flags ${shell}/libexec/vpnwrap/vpnwrap \
              --prefix PATH : $out/bin \
              --prefix PATH : ${pkgs.lib.makeBinPath (runtimeInputs pkgs)}
            ln -s ${identity}/bin/vpn-identity-provisioner $out/bin/vpn-identity-provisioner
            ln -s ${identity}/bin/vpn-identity-client $out/bin/vpn-identity-client
            cp -r ${shell}/libexec $out/libexec
          '';
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          cargoCheck =
            name: command:
            pkgs.rustPlatform.buildRustPackage {
              pname = name;
              version = "0.1.0";
              src = rustSrc;
              cargoLock.lockFile = ./Cargo.lock;
              # `cargo clippy` and `cargo fmt` need their components on PATH.
              nativeBuildInputs = with pkgs; [
                clippy
                rustfmt
              ];
              doCheck = false;
              buildPhase = command;
              installPhase = "touch $out";
            };
        in
        {
          default = self.packages.${system}.default;
          fmt = cargoCheck "check-fmt" "cargo fmt --all --check";
          clippy = cargoCheck "check-clippy" "cargo clippy --workspace --all-targets -- -D warnings";
          shellcheck = pkgs.runCommand "check-shellcheck" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
            find ${shellSrc} -type f -not -path '*/certs/*' -print0 |
              xargs -0 shellcheck -x -P ${shellSrc}/libexec/vpnwrap
            shellcheck ${./nix/tests/providers/testvpn}
            touch $out
          '';
          # Production ships one provider. The test backend lives in
          # nix/tests/ and is never installed; this fails the day one lands in
          # libexec/ by accident.
          providers = pkgs.runCommand "check-providers" { } ''
            test "$(ls ${self.packages.${system}.default}/libexec/vpnwrap/providers)" = pia
            touch $out
          '';
          provisioner = import ./nix/tests/provisioner.nix {
            inherit pkgs;
            vpnwrap = self.packages.${system}.default;
            testScript = builtins.readFile ./nix/tests/provisioner.py;
          };
        }
      );

      # The live sandbox test, runnable without a privileged build:
      #   nix run .#apps.x86_64-linux.live-test
      apps = forAllSystems (system: {
        live-test = {
          type = "app";
          program = "${(sandboxTest system).driver}/bin/nixos-test-driver";
        };
      });

      nixosModules.default =
        { pkgs, lib, ... }:
        {
          imports = [ ./nix/module.nix ];
          services.vpnwrap.package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        };

      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.mkShell {
            packages =
              (runtimeInputs pkgs)
              ++ (with pkgs; [
                cargo
                rustc
                clippy
                rustfmt
                shellcheck
                nixfmt
                jq
              ]);
          };
        }
      );
    };
}
