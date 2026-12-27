# vpn-provisioner/module.nix --- the provider services
#
# One template pair (socket + service) for the identity provisioner, and one
# instantiation per enabled provider. systemd owns the sockets, so discovery is
# a directory listing and a provider starts on its first connection.
#
# This module is self-contained: import it, set `services.vpnwrap.provisioner`,
# and the host serves identities. The package carries the client as well as the
# provisioner; vpnwrap depends on the same package for the client. The sandbox
# and the command are packages, not modules; the provisioner is tested on its
# own in `vpn-provisioner/tests/`.
#
# The operator supplies one secret per provider outside the Nix store:
#
#   /etc/vpnwrap/secrets/pia        root:root 0400
#
# The package must provide `vpn-identity-provisioner`; the flake's
# `nixosModules.vpn-provisioner` injects it, so importing this file directly
# requires setting `services.vpnwrap.provisioner.package`.

{
  config,
  lib,
  ...
}:

let
  cfg = config.services.vpnwrap.provisioner;

  enabledProviders = lib.filter (name: cfg.providers.${name}.enable) (lib.attrNames cfg.providers);
in
{
  options.services.vpnwrap.provisioner = {
    enable = lib.mkEnableOption "the vpnwrap identity provisioner";

    package = lib.mkOption {
      type = lib.types.package;
      description = ''
        The vpn-provisioner package: the provisioner binary, its client and the
        provider scripts.
      '';
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "vpnwrap";
      description = ''
        Group allowed to use the provider sockets. The operator adds users; the
        module never does.
      '';
    };

    secretsDirectory = lib.mkOption {
      type = lib.types.path;
      default = "/etc/vpnwrap/secrets";
      description = ''
        Directory holding one flat secret per provider, named after the
        provider. Outside the Nix store, root-owned.
      '';
    };

    providersDirectory = lib.mkOption {
      type = lib.types.path;
      default = "${cfg.package}/libexec/vpnwrap/providers";
      defaultText = lib.literalExpression "\${config.services.vpnwrap.provisioner.package}/libexec/vpnwrap/providers";
      description = ''
        Directory holding one directory per provider, named after the provider
        and containing its `provisioner` script and whatever that script needs.
        The default is the package's own; point it elsewhere to add a provider
        without rebuilding the package.
      '';
    };

    providers = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Enable this provider's provisioner.";
          };
        }
      );
      default = { };
      example = {
        pia = { };
        mullvad = { };
      };
      description = ''
        Per-provider provisioner instances. The attribute name is the provider
        name: it selects the provider script, the socket (`<name>.sock`), the
        credential (`<secretsDirectory>/<name>`) and the token directory.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${cfg.group} = { };

    # Created once by tmpfiles, not by each unit: a shared RuntimeDirectory
    # would change owner as instances start and stop.
    systemd.tmpfiles.rules = [ "d /run/vpnwrap/provisioners 0755 root root -" ];

    # The template: `%i` is the provider name.
    # No `wantedBy` on the template: systemd would try to instantiate it from
    # sockets.target as `@sockets`, which then fails forever looking for a
    # credential named after the target. Instances are enabled below, through
    # the target's own `wants`.
    systemd.sockets."vpnwrap-provisioner@" = {
      description = "vpnwrap identity socket for %i";
      # A provider with no secret is not a provider. Without this the socket
      # would exist and every caller would learn the truth only after
      # connecting; with it the socket is never created, discovery does not find
      # it, and the unit reports a failed condition instead of a broken
      # provider. Adding the secret later takes a `systemctl start` of the
      # socket: the condition is evaluated when the unit starts.
      unitConfig.ConditionPathExists = "${cfg.secretsDirectory}/%i";
      socketConfig = {
        ListenStream = "/run/vpnwrap/provisioners/%i.sock";
        SocketMode = "0660";
        SocketGroup = cfg.group;
        Accept = false;
      };
    };

    systemd.services."vpnwrap-provisioner@" = {
      description = "vpnwrap identity provisioner for %i";
      # The socket unit is the entry point; systemd derives this service's
      # instance name from it and starts it on the first connection.
      requires = [ "vpnwrap-provisioner@%i.socket" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      serviceConfig = {
        ExecStart = "${cfg.package}/bin/vpn-identity-provisioner --provider ${cfg.providersDirectory}/%i/provisioner";

        DynamicUser = true;
        # The token file survives restarts and reboots: one mint per token
        # lifetime instead of one per boot.
        StateDirectory = "vpnwrap-provisioner/%i";
        StateDirectoryMode = "0700";
        # One credential per provider, copied in by systemd, 0400.
        LoadCredential = [ "%i:${cfg.secretsDirectory}/%i" ];

        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };

    # Instantiate the template per provider. The instance name goes into the
    # target's `wants` rather than into `systemd.sockets.<instance>`, because
    # the latter would emit a unit file that shadows the template.
    systemd.targets.sockets.wants = map (name: "vpnwrap-provisioner@${name}.socket") enabledProviders;

    environment.systemPackages = [ cfg.package ];
  };
}
