# The provisioner VM test: the module's shape (vpn-provisioner/design.md §8, §9).
#
# systemd owns the socket, so it exists before the service does and the service
# starts on the first connection. The kernel enforces the group at connect; the
# credential lives outside the store and is copied in by systemd; the provider's
# state lives in the unit's own state directory.

SOCKET = "/run/vpnwrap/provisioners/testvpn.sock"
UNIT = "vpnwrap-provisioner@testvpn.service"

client.start()
client.wait_for_unit("multi-user.target")

# --- the socket is systemd's --------------------------------------------------

client.wait_for_file(SOCKET, timeout=60)
mode_and_group = client.succeed("stat -c '%%a %%G' %s" % SOCKET).strip()
assert mode_and_group == "660 vpnwrap", mode_and_group

# The service has not run: nothing has connected yet.
assert client.succeed("systemctl is-active %s || true" % UNIT).strip() in (
    "inactive",
    "activating",
), "the service started without a connection"

# --- a group member gets a configuration -------------------------------------

# The client generates the keypair and merges it; the provisioner passes the
# provider's answer through, so every line of the fixture is still there and the
# only addition is PrivateKey.
out = client.succeed("runuser -u member -- vpn-identity-client --provider testvpn")
fixture = client.succeed("cat /etc/vpnwrap-test/providers/testvpn/testvpn.conf")
for line in fixture.splitlines():
    if line.strip() and not line.startswith("#"):
        assert line in out, "the provisioner altered the provider's answer: %r" % line
assert "PrivateKey = " in out, "the client did not merge a private key:\n%s" % out

# The key the client generated is the key the provider registered.
private = [
    line.split("=", 1)[1].strip()
    for line in out.splitlines()
    if line.strip().lower().startswith("privatekey")
][0]
public = client.succeed("printf '%%s\\n' '%s' | wg pubkey" % private).strip()
state = "/var/lib/private/vpnwrap-provisioner/testvpn/last-key"
client.wait_for_file(state, timeout=60)
assert (
    client.succeed("cat %s" % state).strip() == public
), "the provider registered a different key"

# The first connection started the service, which is the point of the socket
# unit: no timer, no polling, no always-on daemon.
client.wait_for_unit(UNIT, timeout=60)

# --- a provider with no secret has no socket ----------------------------------

# The socket unit carries ConditionPathExists on the operator's secret, so a
# provider whose secret is missing is never listening: discovery cannot find it,
# and nothing is told a provider exists until it can serve.
client.fail("test -e /run/vpnwrap/provisioners/nosecret.sock")
assert (
    client.succeed(
        "systemctl show -p ConditionResult --value vpnwrap-provisioner@nosecret.socket"
    ).strip()
    == "no"
), "the socket for a provider with no secret was started"
assert (
    client.succeed(
        "systemctl show -p ConditionResult --value vpnwrap-provisioner@testvpn.socket"
    ).strip()
    == "yes"
), "the socket for a provider with a secret was skipped"

# Supplying the secret and starting the socket is enough: the condition is
# evaluated at start, not at boot.
client.succeed("echo 'unused: testvpn needs no credential' > /etc/vpnwrap/secrets/nosecret")
client.succeed("systemctl start vpnwrap-provisioner@nosecret.socket")
client.wait_for_file("/run/vpnwrap/provisioners/nosecret.sock", timeout=30)

# --- the unit's shape ---------------------------------------------------------

assert client.succeed("systemctl show -p DynamicUser --value %s" % UNIT).strip() == "yes"
uid = client.succeed("ps -o uid= -C vpn-identity-provisioner | tr -d ' '").strip()
assert uid not in ("", "0"), "the provisioner runs as %r" % uid

# The provider's state is in the unit's state directory, private to the DynamicUser.
client.wait_for_file(state, timeout=60)
assert client.succeed("stat -c '%%a' %s" % state).strip() == "600", "the state file is not 0600"

# --- the group is the gate ----------------------------------------------------

code = client.succeed(
    "set +e; runuser -u outsider -- vpn-identity-client --provider testvpn "
    ">/dev/null 2>&1; echo $?"
)
assert code.strip() == "13", "an outsider got %r, not a transport failure" % code

# --- no secret reaches the journal -------------------------------------------

journal = client.succeed("journalctl -u %s --no-pager" % UNIT)
# The provider is named after its directory, not after the script's file name,
# which is `provisioner` for every provider.
assert "serving provider testvpn" in journal, journal
for secret in ("unused: testvpn needs no credential", "192.0.2.1:51820"):
    assert secret not in journal, "%r reached the journal" % secret

# The credential is a copy systemd made, not a path the unit reads: it lives in
# the service's own credential directory, 0400, and it is the secret.
credential = "/run/credentials/%s/testvpn" % UNIT
client.wait_for_file(credential, timeout=60)
mode = int(client.succeed("stat -c '%%a' %s" % credential).strip(), 8)
assert mode & 0o007 == 0, "the credential is world-accessible: %o" % mode
assert mode & 0o400, "the credential is not readable by its owner: %o" % mode
assert (
    client.succeed("cat %s" % credential).strip() == "unused: testvpn needs no credential"
)
