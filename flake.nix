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

      # Everything that can change the provisioner crate's build or its tests.
      # Doc edits must not rebuild it.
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
          || rel == "vpn-provisioner"
          || rel == "vpn-provisioner/crates"
          || nixpkgs.lib.hasPrefix "vpn-provisioner/crates/" rel;
      };

      # The shell trees: the installed scripts, and the only thing shellcheck
      # needs. Each project keeps its own root.
      shellSrc = nixpkgs.lib.cleanSourceWith {
        src = ./.;
        filter =
          path: _type:
          let
            root = toString ./.;
            rel = nixpkgs.lib.removePrefix (root + "/") (toString path);
          in
          rel == root
          || rel == "vpn-provisioner"
          || rel == "vpn-provisioner/libexec"
          || nixpkgs.lib.hasPrefix "vpn-provisioner/libexec/" rel
          || rel == "sandbox"
          || rel == "sandbox/bin"
          || nixpkgs.lib.hasPrefix "sandbox/bin/" rel
          || rel == "sandbox/libexec"
          || nixpkgs.lib.hasPrefix "sandbox/libexec/" rel
          || rel == "vpnwrap"
          || rel == "vpnwrap/bin"
          || nixpkgs.lib.hasPrefix "vpnwrap/bin/" rel;
      };

      # The tools the sandbox's sourced client runs, and so the tools the
      # vpnwrap wrapper must put on PATH.
      sandboxRuntimeInputs =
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

      # The sandbox test is live: its tunnel is the endpoint in
      # sandbox/tests/testvpn/sandbox.conf (gitignored, provisioned by hand), so
      # the guest needs internet. A Nix build is sandboxed and QEMU's user-mode
      # network has nothing to forward to from inside one, so the test is not a
      # check: it is an app that runs the sandbox as a user process, after
      # building it sandboxed.
      sandboxTest =
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        import ./sandbox/tests/sandbox.nix {
          inherit pkgs;
          sandbox = self.packages.${system}.sandbox;
          testScript = builtins.readFile ./sandbox/tests/sandbox.py;
        };
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };

          provisioner = import ./vpn-provisioner/package.nix {
            inherit pkgs rustSrc;
          };
          sandbox = import ./sandbox/package.nix {
            inherit pkgs;
            runtimeInputs = sandboxRuntimeInputs pkgs;
          };
          vpnwrap = import ./vpnwrap/package.nix {
            inherit
              pkgs
              provisioner
              sandbox
              ;
            # The sandbox command carries its own tools; the CLI needs setpriv.
            runtimeInputs = [ pkgs.util-linux ];
          };
        in
        {
          # The command. It depends on the provisioner package (for the client)
          # and the sandbox package, not on the service; if the service is not
          # enabled, the client fails at runtime.
          default = vpnwrap;
          vpnwrap = vpnwrap;
          # The standalone sandbox.
          sandbox = sandbox;
          # The service package: the provisioner, its client and the providers.
          vpn-provisioner = provisioner;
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
            find ${shellSrc} -type f ! -name '*.crt' -print0 |
              xargs -0 -r shellcheck -x -P ${shellSrc}/sandbox/libexec/vpnwrap
            shellcheck ${./vpn-provisioner/tests/providers/testvpn/provisioner}
            shellcheck ${./vpn-provisioner/tests/pia.sh} ${./sandbox/tests/rewrite.sh}
            touch $out
          '';
          # Production ships one provider. The test backend lives in
          # vpn-provisioner/tests/ and is never installed; this fails the day
          # one lands in libexec/ by accident.
          providers = pkgs.runCommand "check-providers" { } ''
            providers=${self.packages.${system}.vpn-provisioner}/libexec/vpnwrap/providers
            test "$(ls "$providers")" = pia
            test -x "$providers/pia/provisioner"
            touch $out
          '';
          provisioner = import ./vpn-provisioner/tests/provisioner.nix {
            inherit pkgs;
            provisioner = self.packages.${system}.vpn-provisioner;
            testScript = builtins.readFile ./vpn-provisioner/tests/provisioner.py;
          };
          # The PIA script against a stub API: the network is replaced, the
          # deployed invocation is not.
          pia =
            pkgs.runCommand "check-pia"
              {
                nativeBuildInputs = with pkgs; [
                  bash
                  coreutils
                  jq
                  gnugrep
                  gnused
                ];
              }
              ''
                bash ${./vpn-provisioner/tests/pia.sh} ${./vpn-provisioner/libexec/vpnwrap/providers/pia}
                touch $out
              '';
          # The fragment rewrite alone, without a namespace.
          sandbox-rewrite =
            pkgs.runCommand "check-sandbox-rewrite"
              {
                nativeBuildInputs = with pkgs; [
                  bash
                  coreutils
                  gawk
                  diffutils
                ];
              }
              ''
                bash ${./sandbox/tests/rewrite.sh} ${./sandbox/libexec/vpnwrap/rewrite.sh}
                touch $out
              '';
        }
      );

      # The live sandbox test, runnable without a privileged build:
      #   nix run .#apps.x86_64-linux.live-test
      apps = forAllSystems (system: {
        live-test = {
          type = "app";
          program = "${(sandboxTest system).driver}/bin/nixos-test-driver";
        };
        vpnwrap = {
          type = "app";
          program = "${self.packages.${system}.vpnwrap}/bin/vpnwrap";
        };
        sandbox = {
          type = "app";
          program = "${self.packages.${system}.sandbox}/bin/vpnwrap-sandbox";
        };
      });

      # The only service is the provisioner. The sandbox and the command are
      # packages: `nix profile install .#sandbox` / `.#vpnwrap`.
      nixosModules =
        let
          provisionerModule =
            { pkgs, lib, ... }:
            {
              imports = [ ./vpn-provisioner/module.nix ];
              services.vpnwrap.provisioner.package =
                lib.mkDefault
                  self.packages.${pkgs.stdenv.hostPlatform.system}.vpn-provisioner;
            };
        in
        {
          default = provisionerModule;
          vpn-provisioner = provisionerModule;
        };

      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.mkShell {
            packages =
              (sandboxRuntimeInputs pkgs)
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
