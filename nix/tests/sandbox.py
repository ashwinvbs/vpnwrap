# The sandbox VM test (design.md §6.2, §10).
#
# The client runs the real CLI as an ordinary user; the payload it starts is a
# probe that reports what it can see and do. The server is the provider's
# stand-in: the tunnel's peer, a resolver that only answers on the tunnel's
# inner address, and an origin to fetch through it.

import re

PROBE = r"""#!/bin/sh
set -u
echo "uid=$(id -u)"
awk '/^Cap/ { print }' /proc/self/status
echo "ifaces=$(ip -o link show | awk -F': ' '{ print $2 }' | sed 's/@.*//' | sort | tr '\n' ' ')"
echo "default=$(ip -4 route show default)"
echo "resolv=$(grep -c '^nameserver' /etc/resolv.conf)"
echo "dns=$(getent -s dns ahosts tunnel.test | head -n 1)"
echo "http=$(curl -s -m 15 http://tunnel.test:8080/marker)"
tap=$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://10.0.2.2:8080/ 2>/dev/null) || tap=unreachable
echo "tap=$tap"
tapdns=$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://10.0.2.3:80/ 2>/dev/null) || tapdns=unreachable
echo "tapdns=$tapdns"
echo "kuid=$(awk '$1 == 0 { print $2 }' /proc/self/uid_map)"
echo "stackuid=$(ps -eo uid=,comm= | awk '$2 == "slirp4netns" { print $1; exit }')"
"""

CONFIG = """[Interface]
PrivateKey = {private_key}
Address = 10.64.0.2/32
MTU = 1420

[Peer]
PublicKey = {server_public_key}
Endpoint = {server_ip}:51820
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25

# vpnwrap: dns = 10.64.0.1
# vpnwrap: probe = tunnel.test
"""

CLIENT_PRIVATE_KEY = "4NJtfP5PNrOKp2Vonm3ZHGJwUDNwU0GtQO6NijDjH28="
SERVER_PUBLIC_KEY = "50zvcBtBLYS3ZvUvyJdblYwRC4uTGFPGEOoz0DXlXS4="


def field(output, name):
    match = re.search(r"^%s=(.*)$" % name, output, re.MULTILINE)
    assert match, "no %s in the probe output:\n%s" % (name, output)
    return match.group(1)


client.start()
server.start()

# --- the stand-in provider ----------------------------------------------------

server.wait_for_unit("wireguard-wg0.service")
server.wait_for_unit("dnsmasq.service")

server.succeed("mkdir -p /srv && echo -n through-the-tunnel > /srv/marker")
server.succeed(
    "systemd-run --unit=origin --working-directory=/srv "
    "python3 -m http.server 8080 --bind 10.64.0.1"
)
server.wait_for_unit("origin.service")
server.wait_until_succeeds("curl -sf -m 2 http://10.64.0.1:8080/marker", timeout=60)

server_ip = server.succeed(
    "ip -4 -o addr show scope global | grep -v wg0 | awk '{print $4}' | cut -d/ -f1 | head -n 1"
).strip()
assert server_ip, "the server has no address on the test network"

# --- the client's configuration ----------------------------------------------

client.wait_for_unit("multi-user.target")
client.succeed(
    "install -d -o tester -g users /home/tester && "
    "cat > /home/tester/tunnel.conf <<'CONFIG'\n"
    + CONFIG.format(
        private_key=CLIENT_PRIVATE_KEY,
        server_public_key=SERVER_PUBLIC_KEY,
        server_ip=server_ip,
    )
    + "CONFIG\n"
    "chown tester:users /home/tester/tunnel.conf && chmod 600 /home/tester/tunnel.conf"
)
client.succeed(
    "cat > /home/tester/probe.sh <<'PROBE'\n" + PROBE + "PROBE\n"
    "chmod 755 /home/tester/probe.sh"
)

run = "runuser -u tester -- vpnwrap --config /home/tester/tunnel.conf -- /home/tester/probe.sh"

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

# The default route is the tunnel, and the resolver is the provider's.
assert field(output, "default").startswith("default dev vpnwrap0"), output
assert field(output, "resolv") == "1", output

# The tunnel carries traffic: a name only the provider's resolver answers, and
# an origin only reachable through the tunnel.
assert field(output, "dns").startswith("10.64.0.1"), output
assert field(output, "http") == "through-the-tunnel", output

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
    "(runuser -u tester -- vpnwrap --config /home/tester/tunnel.conf -- sleep 8 "
    ">/dev/null 2>&1 &)"
)
outer_uid = client.wait_until_succeeds("ps -o uid= -C slirp4netns | tr -d ' '", timeout=60).strip()
assert outer_uid == "100000", "the stack's outer uid is %r" % outer_uid
client.wait_until_succeeds("! pgrep -x slirp4netns", timeout=60)

# --- teardown ----------------------------------------------------------------

client.fail("pgrep -x slirp4netns")
client.fail("ls -d /tmp/vpnwrap.*")
client.fail("pgrep -f '[l]ibexec/vpnwrap/vpnwrap'")

# The command's exit status is the CLI's.
code = client.succeed(
    "set +e; runuser -u tester -- vpnwrap --config /home/tester/tunnel.conf -- sh -c 'exit 7' "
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
    "vpnwrap --config /home/tester/tunnel.conf -- sleep 60 >/dev/null 2>&1 & "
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
stale = client.succeed("ls -d /tmp/vpnwrap.*").strip()
assert stale, "the killed supervisor left no runtime directory to sweep"
client.succeed("runuser -u tester -- vpnwrap --config /home/tester/tunnel.conf -- true")
client.fail("test -e %s" % stale)
client.fail("ls -d /tmp/vpnwrap.*")

# --- fail closed -------------------------------------------------------------

# With the stand-in server gone the tunnel cannot come up, and the command must
# never start: this is invariant 4, the verification that runs before the exec.
server.succeed("ip link set wg0 down")
client.succeed("rm -f /tmp/payload-ran")
client.fail(
    "runuser -u tester -- vpnwrap --config /home/tester/tunnel.conf -- touch /tmp/payload-ran"
)
client.fail("test -e /tmp/payload-ran")
client.fail("pgrep -x slirp4netns")
client.fail("ls -d /tmp/vpnwrap.*")
