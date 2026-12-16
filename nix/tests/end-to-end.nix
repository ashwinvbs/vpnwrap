# vpnwrap --- the end-to-end VM test
#
# One machine plays both sides: the CLI as an ordinary user, and a stand-in
# provider on the host (a WireGuard peer, a resolver that only answers on the
# tunnel's inner address, an origin to fetch, and provider scripts that answer
# with a fragment).
#
# What this covers that the sandbox test cannot: the CLI's own path — argv, a
# fresh keypair per invocation, provider discovery and fallback, the merge of
# the private key into the fragment — and that the command's traffic really
# traverses the tunnel when nobody hands it a configuration.
#
# The provisioner runs as root here, which it does not in production: the
# stand-in provider script has to configure a local WireGuard interface, which
# in production is the provider's own server. The real deployment (DynamicUser,
# a systemd-owned socket, the group gate) is the provisioner test.

{
  pkgs,
  vpnwrap,
  testScript,
}:

let
  serverPrivateKey = "MB8lgTh9Ij1LUbhi/IcYHy3Ncr3TZFRpvMhJWvwVp1A=";
  serverPublicKey = "MSffr7GJA4/UO1BxFy2RWdGX8BMJ/tE5TdcmOHrj0lk=";

  # A stand-in for the provider's API: the caller's public key on stdin, the
  # peer registered, the fragment on stdout.
  stubProvider = pkgs.writeShellScript "stub-provider" ''
    set -eu
    # A provider script brings its own closure, like the real one does.
    export PATH=${
      pkgs.lib.makeBinPath [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        pkgs.gnused
        pkgs.iproute2
        pkgs.wireguard-tools
      ]
    }
    key=$(head -n 1)
    length=$(printf %s "$key" | wc -c)
    if [ "$length" -ne 44 ]; then
      echo "stub: expected a 44-character public key, got $length" >&2
      exit 10
    fi
    printf '%s\n' "$key" >>/var/lib/vpnwrap-test/keys
    endpoint=$(ip -4 -o addr show scope global | grep -v wgsrv |
      awk '{ print $4 }' | cut -d/ -f1 | head -n 1)
    wg set wgsrv peer "$key" allowed-ips 10.65.0.2/32
    cat <<EOF
    [Interface]
    Address = 10.65.0.2/32
    MTU = 1420

    [Peer]
    PublicKey = $(cat /etc/vpnwrap-test/server.pub)
    Endpoint = $endpoint:51821
    AllowedIPs = 0.0.0.0/0
    PersistentKeepalive = 25

    # vpnwrap: dns = 10.65.0.1
    # vpnwrap: probe = tunnel.test
    EOF
  '';
in
pkgs.testers.nixosTest {
  name = "vpnwrap-end-to-end";
  inherit testScript;

  nodes.client =
    { ... }:
    {
      environment.systemPackages = [
        vpnwrap
        pkgs.curl
        pkgs.iproute2
        pkgs.procps
        pkgs.python3
        pkgs.wireguard-tools
      ];

      # The stand-in provider's side: a peer, a resolver and an origin, all on
      # the tunnel's inner address.
      networking.wireguard.interfaces.wgsrv = {
        ips = [ "10.65.0.1/24" ];
        listenPort = 51821;
        privateKeyFile = "${pkgs.writeText "wgsrv.key" serverPrivateKey}";
      };
      networking.firewall.interfaces.wgsrv.allowedUDPPorts = [ 53 ];
      networking.firewall.interfaces.wgsrv.allowedTCPPorts = [ 8080 ];

      services.dnsmasq = {
        enable = true;
        settings = {
          bind-dynamic = true;
          listen-address = "10.65.0.1";
          no-resolv = true;
          no-hosts = true;
          address = "/tunnel.test/10.65.0.1";
        };
      };

      environment.etc."vpnwrap-test/server.pub".text = serverPublicKey;
      environment.etc."vpnwrap-test/providers/stub".source = stubProvider;
      environment.etc."vpnwrap-test/providers/broken".source = pkgs.writeShellScript "broken-provider" ''
        echo "broken: no identity for you" >&2
        exit 10
      '';
      environment.etc."vpnwrap-test/providers/unknown".source =
        pkgs.writeShellScript "unknown-provider" ''
          echo "unknown: the registration may have happened" >&2
          exit 11
        '';

      # One provisioner per stand-in provider. `--socket` is the fallback for
      # running outside systemd's socket activation; the module's socket units
      # arrive with stage 5.
      systemd.services.vpnwrap-provisioner-stub = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${vpnwrap}/bin/vpn-identity-provisioner --provider stub --providers-dir /etc/vpnwrap-test/providers --socket /run/vpnwrap/provisioners/stub.sock";
          UMask = "0007";
          Group = "vpnwrap";
        };
      };
      systemd.services.vpnwrap-provisioner-broken = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${vpnwrap}/bin/vpn-identity-provisioner --provider broken --providers-dir /etc/vpnwrap-test/providers --socket /run/vpnwrap/provisioners/broken.sock";
          UMask = "0007";
          Group = "vpnwrap";
        };
      };
      systemd.services.vpnwrap-provisioner-unknown = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${vpnwrap}/bin/vpn-identity-provisioner --provider unknown --providers-dir /etc/vpnwrap-test/providers --socket /run/vpnwrap-test/unknown.sock";
          RuntimeDirectory = "vpnwrap-test";
          UMask = "0007";
          Group = "vpnwrap";
        };
      };
      systemd.tmpfiles.rules = [
        "d /run/vpnwrap/provisioners 0755 root root -"
        "d /var/lib/vpnwrap-test 0755 root root -"
      ];

      users.groups.vpnwrap = { };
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
