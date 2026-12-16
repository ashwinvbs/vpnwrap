# vpnwrap --- the sandbox VM test
#
# Two machines: a stand-in WireGuard server (the provider's peer, its resolver
# and an HTTP origin, all on the tunnel's inner address) and a client that runs
# vpnwrap as an ordinary user. The assertions are the four invariants, the
# fail-closed path, and teardown (design.md §6.2, §10).
#
# The keys below are test keys: they protect a stand-in server inside a VM and
# nothing else. They are here rather than generated at run time so the server's
# peer configuration can be declarative.

{
  pkgs,
  vpnwrap,
  testScript,
}:

let
  serverPrivateKey = "OML+fMO2lLnlwzQAUc2u9vVdQNDb4FSEqkru2gqNn3Y=";
  clientPublicKey = "tIIKtboCeMpLcLd5XHbQdBxdu61ZQ/OCQhZPhKeKcCs=";
in
pkgs.testers.nixosTest {
  name = "vpnwrap-sandbox";
  inherit testScript;

  nodes.server =
    { ... }:
    {
      networking.firewall.allowedUDPPorts = [
        53
        51820
      ];
      networking.firewall.allowedTCPPorts = [ 8080 ];

      # The provider's peer: the tunnel's inner address, a resolver that only
      # answers there, and an origin to fetch through the tunnel.
      networking.wireguard.interfaces.wg0 = {
        ips = [ "10.64.0.1/24" ];
        listenPort = 51820;
        privateKeyFile = "${pkgs.writeText "wg-server.key" serverPrivateKey}";
        peers = [
          {
            publicKey = clientPublicKey;
            allowedIPs = [ "10.64.0.2/32" ];
          }
        ];
      };

      services.dnsmasq = {
        enable = true;
        settings = {
          bind-dynamic = true;
          listen-address = "10.64.0.1";
          no-resolv = true;
          no-hosts = true;
          address = "/tunnel.test/10.64.0.1";
        };
      };

      environment.systemPackages = [ pkgs.python3 ];
    };

  nodes.client =
    { ... }:
    {
      environment.systemPackages = [
        vpnwrap
        pkgs.curl
        pkgs.iproute2
        pkgs.procps
        pkgs.wireguard-tools
      ];

      # The CLI runs unprivileged: a user namespace and a subordinate id range
      # for the stack's uid are the host prerequisites (design.md §9).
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
