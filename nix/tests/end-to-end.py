# The end-to-end VM test: the CLI's own path (design.md §4, §11 stage 4).
#
# The sandbox test proves the invariants with a configuration handed to the
# CLI. This one hands it nothing: the keypair, the provider choice, the socket
# round trip and the merge are all the CLI's, and the only thing the stand-in
# provider does is answer.

import re

MARKER = "through-the-tunnel"


def field(output, name):
    match = re.search(r"^%s=(.*)$" % name, output, re.MULTILINE)
    assert match, "no %s in the output:\n%s" % (name, output)
    return match.group(1)


client.start()

# --- the stand-in provider ----------------------------------------------------

client.wait_for_unit("wireguard-wgsrv.service")
client.wait_for_unit("dnsmasq.service")
client.wait_for_unit("vpnwrap-provisioner-stub.service")
client.wait_for_unit("vpnwrap-provisioner-broken.service")
client.wait_for_unit("vpnwrap-provisioner-unknown.service")
client.wait_for_file("/run/vpnwrap/provisioners/stub.sock", timeout=60)
client.wait_for_file("/run/vpnwrap/provisioners/broken.sock", timeout=60)
client.wait_for_file("/run/vpnwrap-test/unknown.sock", timeout=60)

client.succeed("mkdir -p /srv && echo -n %s > /srv/marker" % MARKER)
client.succeed(
    "systemd-run --unit=origin --working-directory=/srv "
    "python3 -m http.server 8080 --bind 10.65.0.1"
)
client.wait_for_unit("origin.service")
client.wait_until_succeeds("curl -sf -m 2 http://10.65.0.1:8080/marker", timeout=60)

# --- the happy path, without a configuration ---------------------------------

# Two sockets are present (one works, one refuses), so a run that succeeds has
# discovered the directory and skipped a definite failure. Three runs also show
# that each invocation is independent.
for attempt in range(3):
    body = client.succeed(
        "runuser -u tester -- vpnwrap -- curl -s -m 20 http://tunnel.test:8080/marker"
    )
    assert body == MARKER, "run %d fetched %r" % (attempt, body)

# Each run registered its own public key: the caller generates the keypair, and
# only the public half is ever sent.
keys = client.succeed("sort -u /var/lib/vpnwrap-test/keys | wc -l")
assert int(keys) == 3, "expected three distinct public keys, got %s" % keys

# The exit status is the command's own.
code = client.succeed("set +e; runuser -u tester -- vpnwrap -- sh -c 'exit 5'; echo $?")
assert code.strip() == "5", "the exit status was %r" % code

# --- the failure paths --------------------------------------------------------

# A definite failure from the only provider: the command never starts.
client.succeed("rm -f /tmp/payload-ran")
client.fail(
    "runuser -u tester -- vpnwrap --provider broken -- touch /tmp/payload-ran"
)
client.fail("test -e /tmp/payload-ran")

# An unknown outcome is terminal: another provider is not tried, and the
# command never starts.
out = client.succeed(
    "set +e; runuser -u tester -- vpnwrap --socket-dir /run/vpnwrap-test "
    "--provider unknown -- touch /tmp/payload-ran 2>&1; echo $?"
)
assert out.strip().splitlines()[-1] != "0", out
assert "not retrying" in out, out
client.fail("test -e /tmp/payload-ran")

# A provider that does not exist is a usage error, not a fallback.
out = client.succeed(
    "set +e; runuser -u tester -- vpnwrap --provider nosuch -- true 2>&1; echo $?"
)
assert out.strip().splitlines()[-1] != "0", out
assert "no provisioner named nosuch" in out, out

# --- teardown ----------------------------------------------------------------

client.fail("pgrep -x slirp4netns")
client.fail("ls -d /tmp/vpnwrap.*")
client.fail("pgrep -f 'vpnwrap --'")

# No sandbox left a device behind either.
assert client.succeed("ip -br link show | grep -c vpnwrap0 || true").strip() == "0"
