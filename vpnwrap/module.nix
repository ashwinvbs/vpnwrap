# vpnwrap/module.nix --- the command
#
# The command is the composition: the provisioner's client turns a public key
# into a wg-quick configuration, the sandbox's client runs the command under it,
# and `vpnwrap` sources both. This module pulls in the two packages and turns on
# both halves; their options stay in their own namespaces, so a host can still
# import `vpn-provisioner/module.nix` or `sandbox/module.nix` alone.

{
  config,
  lib,
  ...
}:

let
  cfg = config.services.vpnwrap;
in
{
  imports = [
    ../vpn-provisioner/module.nix
    ../sandbox/module.nix
  ];

  options.services.vpnwrap = {
    enable = lib.mkEnableOption "vpnwrap, per-invocation WireGuard sandboxes";

    package = lib.mkOption {
      type = lib.types.package;
      description = ''
        The vpnwrap package: the `vpnwrap` command, which depends on the
        provisioner and the sandbox.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # The user can still turn one half off; the command needs both to work, but
    # the two packages are useful on their own.
    services.vpnwrap.provisioner.enable = lib.mkDefault true;
    services.vpnwrap.sandbox.enable = lib.mkDefault true;

    environment.systemPackages = [ cfg.package ];
  };
}
