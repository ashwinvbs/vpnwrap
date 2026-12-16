# vpnwrap --- the provisioner VM test
#
# The module, not the sandbox: a socket that systemd owns and the service starts
# lazily on, the group that gates it, a DynamicUser holding one credential, and
# a token cache in the unit's state directory. The provider script is a
# stand-in, so nothing here touches a network.

{
  pkgs,
  vpnwrap,
  testScript,
}:

let
  # A stand-in for the provider script: it answers with a fragment and records
  # the token cache the real one would write.
  stubProvider = pkgs.writeShellScript "stub-pia" ''
    set -eu
    # The provider contract: the token is 0600, in a 0700 state directory.
    umask 077
    key=$(head -n 1)
    printf 'stub: key %s\n' "$key" >&2
    mkdir -p "$STATE_DIRECTORY"
    printf '%s\n%s\n' "$(date +%s)" "test-token" >"$STATE_DIRECTORY/token"
    cat <<EOF
    [Interface]
    Address = 10.66.0.2/32
    MTU = 1420

    [Peer]
    PublicKey = 5N4pM6wJ7tq3Yk1jX2bV8cZ9dR0eF1gH2iJ3kL4mN5o=
    Endpoint = 192.0.2.1:51820
    AllowedIPs = 0.0.0.0/0
    PersistentKeepalive = 25

    # vpnwrap: dns = 10.66.0.1
    # vpnwrap: probe = tunnel.test
    EOF
  '';
in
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
        providers.pia = { };
      };

      # The operator's side of the contract: a secret outside the store.
      environment.etc."vpnwrap/secrets/pia" = {
        mode = "0400";
        text = "puser:ppass";
      };
      environment.etc."vpnwrap-test/providers/pia".source = stubProvider;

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
