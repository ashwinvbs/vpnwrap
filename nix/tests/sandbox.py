# The sandbox VM test (design.md §6.2, §10).
#
# One machine. The CLI runs as an ordinary user against the module's socket and
# the testvpn backend, whose answer is the configuration this script reads from
# the host and writes into the guest. There is no bespoke peer: the tunnel is
# whatever that configuration names.
#
# The configuration is a real provider's, provisioned by hand and gitignored — it
# carries a private key, so it is not part of the flake source either. The driver
# reads it here and installs it in the guest.
#
# The payload is a probe that reports what it can see and do. The sandbox's own
# verification is what proves the tunnel carries traffic before the payload
# exists, so a payload that runs at all is a payload behind a working tunnel.

import os
import re

# Leftovers can be in either base, depending on whether the run had an
# XDG_RUNTIME_DIR.
LEFTOVERS = "ls -d /tmp/vpnwrap.* /run/user/*/vpnwrap.* 2>/dev/null"

PROBE = r"""#!/bin/sh
set -u
echo "uid=$(id -u)"
awk '/^Cap/ { print }' /proc/self/status
echo "ifaces=$(ip -o link show | awk -F': ' '{ print $2 }' | sed 's/@.*//' | sort | tr '\n' ' ')"
echo "default=$(ip -4 route show default)"
echo "resolv=$(grep -c '^nameserver' /etc/resolv.conf)"
tap=$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://10.0.2.2:8080/ 2>/dev/null) || tap=unreachable
echo "tap=$tap"
tapdns=$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://10.0.2.3:80/ 2>/dev/null) || tapdns=unreachable
echo "tapdns=$tapdns"
echo "kuid=$(awk '$1 == 0 { print $2 }' /proc/self/uid_map)"
echo "stackuid=$(ps -eo uid=,comm= | awk '$2 == "slirp4netns" { print $1; exit }')"
"""


def field(output, name):
    match = re.search(r"^%s=(.*)$" % name, output, re.MULTILINE)
    assert match, "no %s in the probe output:\n%s" % (name, output)
    return match.group(1)


# The tunnel is a real provider's, and the configuration is provisioned by hand
# because VPNBook hands it over with a private key — no key material belongs in
# the repository, so sandbox.conf is gitignored (provisioner.conf next to it is
# the keyless fragment the provisioner test uses). Read from the repository root
# and installed in the guest as testvpn.conf, the name the provider reads.
CONFIG_FILE = os.environ.get(
    "VPNWRAP_TEST_CONFIG", "nix/tests/providers/testvpn/sandbox.conf"
)
assert os.path.exists(CONFIG_FILE), (
    "no configuration at %s (run this from the repository root).\n"
    "\n"
    "Provision one by hand:\n"
    "  1. open https://www.vpnbook.com/freevpn/wireguard-vpn in a browser —\n"
    "     the page is captcha-gated, so a script cannot fetch a configuration;\n"
    "  2. generate one and download the .conf file;\n"
    "  3. install it as %s, mode 0600.\n"
    "\n"
    "That path is gitignored: the configuration carries VPNBook's private key."
    % (CONFIG_FILE, CONFIG_FILE)
)
config = open(CONFIG_FILE).read()

client.start()
client.wait_for_unit("multi-user.target")

# The provider reads its configuration from next to itself, in the guest.
client.succeed(
    "install -d -m 755 /etc/vpnwrap-test/providers/testvpn && "
    "cat > /etc/vpnwrap-test/providers/testvpn/testvpn.conf <<'CONFIG'\n"
    + config
    + "CONFIG\n"
)

# This test is live: the tunnel is the one the fixture names, so the guest needs a
# way out. Nix builds are sandboxed, and QEMU's user-mode network has nothing to
# forward to from inside one, which is why this is an app rather than a check:
#
#   nix run .#apps.x86_64-linux.live-test
#
# Without network the handshake fails with "0 B received", which says nothing
# about why; this says it up front.
egress = client.succeed(
    "curl -s -m 5 -o /dev/null -w '%{http_code}' http://1.1.1.1/ || true"
).strip()
assert egress not in ("", "000"), (
    "the guest has no internet, so the tunnel cannot be tested: run "
    "`nix run .#apps.x86_64-linux.live-test` from a writable directory"
)

# The socket exists before the service runs: it starts on the first connection.
client.wait_for_file("/run/vpnwrap/provisioners/testvpn.sock", timeout=60)
client.succeed(
    "cat > /home/tester/probe.sh <<'PROBE'\n" + PROBE + "PROBE\n"
    "chmod 755 /home/tester/probe.sh"
)

run = "runuser -u tester -- vpnwrap -- /home/tester/probe.sh"

# --- the four invariants, from inside ----------------------------------------

output = client.succeed(run)

# The command is the caller's uid, mapped to 0 inside the namespace.
assert field(output, "uid") == "0", output
assert field(output, "kuid") == "1000", output

# Invariant 1: no capabilities, in any set.
for capability in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"):
    assert re.search(r"^%s:\s+0+$" % capability, output, re.MULTILINE), (
        "%s is not empty:\n%s" % (capability, output)
    )

# The namespace holds the loopback, the tunnel and the stack's tap, and none of
# the host's interfaces.
assert field(output, "ifaces") == "lo tap0 vpnwrap0 ", output

# The default route is the tunnel, and the resolver is the one the fragment
# named (DNS= in the configuration, since it carries one).
assert field(output, "default").startswith("default dev vpnwrap0"), output
assert int(field(output, "resolv")) >= 1, output

# Invariant 2: the payload has no path to the stack's gateway or its DNS proxy.
assert field(output, "tap") == "unreachable", output
assert field(output, "tapdns") == "unreachable", output

# Invariant 3: the stack runs at a different uid. Inside the namespace the
# kernel translates both uids into the caller's mapping: the payload is 0, the
# stack is 1, and 1 is the caller's first subordinate id outside.
assert field(output, "stackuid") == "1", output

# The same, from the host: the stack's outer uid is the first id of the
# caller's subordinate range (uid 1 inside maps to 100000 outside), which is
# what keeps it out of the payload's reach.
client.succeed(
    "(runuser -u tester -- vpnwrap -- sleep 8 "
    ">/tmp/stackcheck.log 2>&1 &)"
)
client.sleep(3)
assert client.succeed("pgrep -x slirp4netns || true").strip(), (
    "the stack never came up:\n" + client.succeed("cat /tmp/stackcheck.log")
)
outer_uid = client.succeed("ps -o uid= -C slirp4netns | tr -d ' '").strip()
assert outer_uid == "100000", "the stack's outer uid is %r" % outer_uid
client.wait_until_succeeds("! pgrep -x slirp4netns", timeout=60)

# --- the CLI's own paths ------------------------------------------------------

# A provider that does not exist is a usage error, not a fallback: it fails
# before any sandbox exists, so this needs no backend at all.
out = client.succeed(
    "set +e; runuser -u tester -- vpnwrap --provider nosuch -- true 2>&1; echo $?"
)
assert out.strip().splitlines()[-1] != "0", out
assert "no provisioner named nosuch" in out, out

# --- the runtime directory prefers the user's tmpfs --------------------------

# The merged configuration carries the private key, so it goes to
# $XDG_RUNTIME_DIR when the caller has one, and only falls back to $TMPDIR.
client.succeed("install -d -o tester -m 700 /run/user/1000")
client.succeed(
    "(runuser -u tester -- env XDG_RUNTIME_DIR=/run/user/1000 "
    "vpnwrap -- sleep 6 >/dev/null 2>&1 &)"
)
client.sleep(3)
in_tmpfs = client.succeed("ls -d /run/user/1000/vpnwrap.* 2>/dev/null || true").strip()
assert in_tmpfs, "the runtime directory was not created under XDG_RUNTIME_DIR"
client.fail("ls -d /tmp/vpnwrap.* 2>/dev/null")
client.wait_until_succeeds("! ls -d /run/user/1000/vpnwrap.* 2>/dev/null", timeout=60)

# --- teardown ----------------------------------------------------------------

client.fail("pgrep -x slirp4netns")
client.fail(LEFTOVERS)
client.fail("pgrep -f '[l]ibexec/vpnwrap/vpnwrap'")

# The command's exit status is the CLI's.
code = client.succeed(
    "set +e; runuser -u tester -- vpnwrap -- sh -c 'exit 7' "
    ">/dev/null 2>&1; echo $?"
)
assert code.strip() == "7", "the exit status was %r" % code

# --- a SIGKILLed supervisor leaves nothing running ----------------------------

# The one gap a shell cannot close for itself is a supervisor that dies without
# running its trap. PDEATHSIG carries the kill down the tree; the runtime
# directory is swept by the next invocation.
# setpriv execs rather than forks, so the pid the shell records is the
# supervisor's own.
client.succeed(
    "(setpriv --reuid=1000 --regid=100 --init-groups -- "
    "vpnwrap -- sleep 60 >/dev/null 2>&1 & "
    "echo $! > /tmp/supervisor.pid)"
)
client.wait_until_succeeds("pgrep -x slirp4netns", timeout=60)
supervisor = client.succeed("cat /tmp/supervisor.pid").strip()
assert supervisor, "no supervisor to kill"
# The supervisor is `bash <script>`: its comm is bash, and its command line is
# the script.
assert client.succeed("ps -o comm= -p %s" % supervisor).strip() == "bash", supervisor
client.succeed("kill -9 %s" % supervisor)
# The bracket keeps the check from matching its own command line.
client.wait_until_succeeds("! pgrep -x slirp4netns", timeout=60)
client.wait_until_succeeds("! pgrep -f '[l]ibexec/vpnwrap/vpnwrap'", timeout=60)
client.wait_until_succeeds("! pgrep -f '[v]pnwrap/sandbox'", timeout=60)
client.wait_until_succeeds("! pgrep -f '[v]pnwrap/namespace'", timeout=60)

# The stale directory is still there (nothing could remove it), and the next
# invocation sweeps it.
stale = client.succeed(LEFTOVERS + " || true").strip()
assert stale, "the killed supervisor left no runtime directory to sweep"
client.succeed("runuser -u tester -- vpnwrap -- true")
client.fail("test -e %s" % stale)
client.fail(LEFTOVERS)

# --- fail closed -------------------------------------------------------------

# Without an identity there is nothing to build a sandbox from, and the command
# must never start. The tunnel's own verification cannot be provoked without a
# peer to break, so this is the fail-closed path the test can still drive.
client.succeed("cp /etc/vpnwrap-test/providers/testvpn/testvpn.conf /run/testvpn.conf")
client.succeed("rm -f /etc/vpnwrap-test/providers/testvpn/testvpn.conf /tmp/payload-ran")
client.fail("runuser -u tester -- vpnwrap -- touch /tmp/payload-ran")
client.fail("test -e /tmp/payload-ran")
client.succeed("cp /run/testvpn.conf /etc/vpnwrap-test/providers/testvpn/testvpn.conf")
client.fail("pgrep -x slirp4netns")
client.fail(LEFTOVERS)
