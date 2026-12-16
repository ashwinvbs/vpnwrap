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
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };

          # A provider script is a process the provisioner runs: its own
          # closure, so the unit needs no PATH of its own.
          piaProvider = pkgs.writeShellApplication {
            name = "pia";
            bashOptions = [
              "nounset"
              "pipefail"
            ];
            runtimeInputs = [
              pkgs.coreutils
              pkgs.curl
              pkgs.gnugrep
              pkgs.gnused
              pkgs.jq
            ];
            text = builtins.readFile ./libexec/vpnwrap/providers/pia;
          };
        in
        {
          default = pkgs.rustPlatform.buildRustPackage {
            pname = "vpnwrap";
            version = "0.1.0";
            src = rustSrc;
            cargoLock.lockFile = ./Cargo.lock;
            cargoBuildFlags = [
              "--package"
              "vpn-identity"
            ];
            # The crate's tests drive the provider script, which needs curl
            # and jq at run time.
            nativeBuildInputs = [
              pkgs.curl
              pkgs.jq
            ];
            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin
              for bin in vpn-identity-provisioner vpn-identity-client; do
                install -Dm755 target/${pkgs.stdenv.hostPlatform.rust.rustcTarget}/release/$bin $out/bin/$bin
              done
              install -Dm755 ${piaProvider}/bin/pia $out/libexec/vpnwrap/providers/pia
              install -Dm644 ${./libexec/vpnwrap/certs/ca.rsa.4096.crt} $out/libexec/vpnwrap/certs/ca.rsa.4096.crt
              runHook postInstall
            '';
          };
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
              nativeBuildInputs = [
                pkgs.clippy
                pkgs.rustfmt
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
            find ${shellSrc} -type f -not -path '*/certs/*' -print0 | xargs -0 shellcheck
            touch $out
          '';
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.mkShell {
            packages = with pkgs; [
              cargo
              rustc
              clippy
              rustfmt
              shellcheck
              nixfmt
              curl
              jq
              iproute2
              wireguard-tools
              nftables
              util-linux
              libcap
              slirp4netns
              passt
            ];
          };
        }
      );
    };
}
