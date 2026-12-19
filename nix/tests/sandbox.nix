# vpnwrap --- the sandbox VM test
#
# One machine, no bespoke peer: the client runs the module with the testvpn
# backend, whose answer is a configuration provisioned on the host — the driver
# writes it into the guest as testvpn.conf — and the tunnel is whatever that
# configuration names. The assertions are the four invariants, teardown, and the fail-closed
# path (design.md §6.2, §10).
#
# The configuration is a real provider's, provisioned by hand and gitignored,
# because VPNBook hands it over with a private key:
#
#   1. open https://www.vpnbook.com/freevpn/wireguard-vpn in a browser (the page
#      is captcha-gated, so a script cannot fetch a configuration);
#   2. generate one and download the .conf file;
#   3. install it as nix/tests/providers/testvpn/sandbox.conf, mode 0600;
#   4. nix run .#apps.x86_64-linux.live-test
#
# The test is live, so it needs the guest to have internet, which a sandboxed
# Nix build does not give it. It is therefore an app, not a check:
#
#   nix run .#apps.x86_64-linux.live-test
#
# The fixture's identity is disposable and expires; when it does, the handshake
# stops completing and this check goes red. That is the price of a live
# backend.

{
  pkgs,
  vpnwrap,
  testScript,
}:

pkgs.testers.nixosTest {
  name = "vpnwrap-sandbox";
  inherit testScript;

  nodes.client =
    { ... }:
    {
      imports = [ ../../nix/module.nix ];

      services.vpnwrap = {
        enable = true;
        package = vpnwrap;
        providersDirectory = "/etc/vpnwrap-test/providers";
        providers.testvpn = { };
      };

      # The provider runs from a unit with no PATH of its own, so it is installed
      # with an absolute shebang — the same treatment writeShellApplication gives
      # pia. The script and its configuration stay the source of truth in
      # nix/tests/providers/.
      environment.etc."vpnwrap-test/providers/testvpn/provisioner".source =
        pkgs.writeShellScript "testvpn" (
          pkgs.lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./providers/testvpn/provisioner)
        );
      environment.etc."vpnwrap/secrets/testvpn".text = "unused: testvpn needs no credential";

      environment.systemPackages = [
        vpnwrap
        pkgs.curl
        pkgs.iproute2
        pkgs.procps
      ];

      # The CLI runs unprivileged: a user namespace and a subordinate id range
      # for the stack's uid are the host prerequisites (design.md §9).
      users.users.tester = {
        isNormalUser = true;
        extraGroups = [ "vpnwrap" ];
        subUidRanges = [
          {
            startUid = 100000;
            count = 65536;
          }
        ];
        subGidRanges = [
          {
            startGid = 100000;
            count = 65536;
          }
        ];
      };
    };
}
