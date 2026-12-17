# vpnwrap --- the provisioner VM test
#
# The module, not the sandbox: a socket that systemd owns and the service starts
# lazily on, the group that gates it, a DynamicUser holding one credential, and
# a token cache in the unit's state directory. The backend is testvpn, whose
# answer is static, so nothing here touches a network.

{
  pkgs,
  vpnwrap,
  testScript,
}:
pkgs.testers.nixosTest {
  name = "vpnwrap-provisioner";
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
      environment.etc."vpnwrap-test/providers/testvpn/testvpn.conf".source =
        ./providers/testvpn/testvpn.conf;

      environment.systemPackages = [
        vpnwrap
        pkgs.wireguard-tools
      ];

      users.users.member = {
        isNormalUser = true;
        extraGroups = [ "vpnwrap" ];
      };
      users.users.outsider.isNormalUser = true;
    };
}
