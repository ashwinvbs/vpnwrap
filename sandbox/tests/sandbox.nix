# vpnwrap --- the sandbox VM test
#
# One machine, no provisioner: the sandbox's only input is a wg-quick
# configuration, and this test hands it one. The tunnel is whatever that
# configuration names; the assertions are the four invariants, teardown, and the
# fail-closed path (design.md §6.2, §10).
#
# The configuration is testvpn's: a real provider's, provisioned by hand and
# gitignored, because VPNBook hands it over with a private key:
#
#   1. open https://www.vpnbook.com/freevpn/wireguard-vpn in a browser (the page
#      is captcha-gated, so a script cannot fetch a configuration);
#   2. generate one and download the .conf file;
#   3. install it as sandbox/tests/testvpn/sandbox.conf, mode 0600;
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
  sandbox,
  testScript,
}:

pkgs.testers.nixosTest {
  name = "vpnwrap-sandbox";
  inherit testScript;

  nodes.client =
    { ... }:
    {
      imports = [ ../module.nix ];

      services.vpnwrap.sandbox = {
        enable = true;
        package = sandbox;
      };

      environment.systemPackages = [
        pkgs.curl
        pkgs.iproute2
        pkgs.procps
      ];

      # The sandbox runs unprivileged: a user namespace and a subordinate id
      # range for the stack's uid are the host prerequisites (design.md §9).
      users.users.tester = {
        isNormalUser = true;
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
