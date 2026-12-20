# sandbox/module.nix --- the sandbox, installed on its own
#
# The sandbox is a command, not a service: it takes a wg-quick configuration and
# a command and runs the command in a namespace whose only egress is the tunnel.
# This module installs the package, which is all a host needs; the host
# prerequisites (a subordinate id range per user) belong to the users, not to
# the module.
#
# `vpnwrap/module.nix` enables this as one half of the command. The sandbox is
# tested on its own in `sandbox/tests/`, with a configuration as its only input.

{
  config,
  lib,
  ...
}:

let
  cfg = config.services.vpnwrap.sandbox;
in
{
  options.services.vpnwrap.sandbox = {
    enable = lib.mkEnableOption "the vpnwrap sandbox";

    package = lib.mkOption {
      type = lib.types.package;
      description = ''
        The sandbox package: the `vpnwrap-sandbox` command and the scripts it
        runs.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];
  };
}
