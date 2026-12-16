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

      # Rust sources and manifests only: doc edits must not rebuild the crate.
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
          || nixpkgs.lib.hasPrefix "crates/" rel;
      };
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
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
            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin
              for bin in vpn-identity-provisioner vpn-identity-client; do
                install -Dm755 target/${pkgs.stdenv.hostPlatform.rust.rustcTarget}/release/$bin $out/bin/$bin
              done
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
