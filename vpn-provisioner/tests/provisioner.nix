# vpnwrap --- the provisioner VM test
#
# The provisioner module on its own: a socket that systemd owns and the service
# starts lazily on, the group that gates it, a DynamicUser holding one
# credential, and a token cache in the unit's state directory. The backend is
# testvpn, whose answer is static, so nothing here touches a network.
#
# No sandbox and no command: this test is the identity side.

{
  pkgs,
  provisioner,
  testScript,
}:
pkgs.testers.nixosTest {
  name = "vpnwrap-provisioner";
  inherit testScript;

  nodes.client =
    { ... }:
    {
      imports = [ ../module.nix ];

      services.vpnwrap.provisioner = {
        enable = true;
        package = provisioner;
        providersDirectory = "/etc/vpnwrap-test/providers";
        providers.testvpn = { };
        # A provider whose secret the operator has not supplied yet.
        providers.nosecret = { };
      };

      # The operator's side of the contract: a secret outside the store.
      environment.etc."vpnwrap/secrets/testvpn" = {
        mode = "0400";
        text = "unused: testvpn needs no credential";
      };
      environment.etc."vpnwrap-test/providers/testvpn/provisioner".source =
        pkgs.writeShellScript "testvpn" (
          pkgs.lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./providers/testvpn/provisioner)
        );
      # This test's fragment, installed under the name the provider reads; in
      # the repository it keeps the name of the test that owns it.
      environment.etc."vpnwrap-test/providers/testvpn/testvpn.conf".source =
        ./providers/testvpn/provisioner.conf;

      environment.systemPackages = [ pkgs.wireguard-tools ];

      users.users.member = {
        isNormalUser = true;
        extraGroups = [ "vpnwrap" ];
      };
      users.users.outsider.isNormalUser = true;
    };
}
