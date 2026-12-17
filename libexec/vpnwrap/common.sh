# shellcheck shell=bash
# Shared shell for vpnwrap: the fragment parser, the files the sandbox binds,
# the firewall, the capability drop, and logging.
#
# Sourced by bin/vpnwrap, libexec/vpnwrap/namespace and
# libexec/vpnwrap/sandbox. Nothing here talks to the network.

# shellcheck disable=SC2034 # used by the scripts that source this file

# Where the rest of the shell tree lives. The CLI sits in bin/ in the source
# tree and in libexec/vpnwrap/ in the package, so it resolves this itself.
VPNWRAP_LIBEXEC=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

# The fwmark the WireGuard device carries, and the only thing that lets a packet
# out of the tap (design.md §6.2, invariant 2). The kernel's encapsulated
# packets inherit it from the device's socket; the payload cannot set a mark,
# because SO_MARK needs CAP_NET_ADMIN and the payload has no capabilities at
# all. It is also why the rule works for a root caller, which a uid-based rule
# would not.
VPNWRAP_MARK=0x7670

# The tunnel's interface, and so the name of the wg-quick file: wg-quick takes
# the interface name from the file name.
VPNWRAP_INTERFACE=vpnwrap0
# The userspace stack's interface inside the namespace.
VPNWRAP_TAP=tap0
# The uid the stack runs at inside the user namespace, and so the host uid it
# cannot be traced or signalled from (invariant 3).
VPNWRAP_STACK_UID=1

log() {
	printf 'vpnwrap: %s\n' "$*" >&2
}

die() {
	log "$*"
	exit 1
}

# fragment_value <file> <section> <key>: a wg-quick value, case-insensitively,
# first match wins. Comments and whitespace are stripped.
fragment_value() {
	awk -v section="$2" -v key="$3" '
		/^[[:space:]]*\[/ { current = tolower($0); next }
		current == "[" section "]" {
			line = $0
			sub(/#.*/, "", line)
			position = index(line, "=")
			if (position == 0) next
			name = tolower(substr(line, 1, position - 1))
			gsub(/[[:space:]]/, "", name)
			if (name != key) next
			value = substr(line, position + 1)
			gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
			print value
			exit
		}
	' "$1"
}

# fragment_directive <file> <name>: a `# vpnwrap: name = value` line, which is
# how provider knowledge (the resolver, the probe target) reaches the CLI
# without leaving the provider script. wg-quick ignores comments.
fragment_directive() {
	sed -n "s/^#[[:space:]]*vpnwrap:[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$1" |
		head -n 1
}

# resolv.conf <fragment> <output>: the provider's resolver, reachable only
# through the tunnel. The search domain and the host's options are deliberately
# not inherited.
#
# DNS= in the fragment is what a configuration written for wg-quick carries, so
# it wins; the `# vpnwrap: dns` directive is the fallback for fragments that
# name no resolver of their own. Either way the child strips DNS= before
# wg-quick runs, so wg-quick never writes the host's resolver.
render_resolv_conf() {
	local fragment=$1 out=$2 dns server
	dns=$(fragment_value "$fragment" interface dns)
	[[ -n $dns ]] || dns=$(fragment_directive "$fragment" dns)
	[[ -n $dns ]] || die "the configuration names no resolver"
	{
		printf '# vpnwrap: the provider resolver, reachable only through the tunnel\n'
		while IFS= read -r server; do
			server=${server// /}
			[[ -n $server ]] && printf 'nameserver %s\n' "$server"
		done <<<"${dns//,/$'\n'}"
		printf 'options timeout:2 attempts:2\n'
	} >"$out" || die "cannot write $out"
}

# nsswitch.conf <output>: the host's file with `hosts` forced to `files dns`.
#
# NixOS puts `mymachines` and `myhostname` before `dns`. Both answer out of the
# host's /run, which a network namespace does not isolate, and a NOTFOUND from
# either ends the lookup: inside the sandbox a name would never reach the
# provider's resolver. `files dns` is the whole lookup we want here.
render_nsswitch() {
	local out=$1
	{
		if [[ -r /etc/nsswitch.conf ]]; then
			awk '
				/^[[:space:]]*hosts:/ {
					if (!seen) { print "hosts: files dns"; seen = 1 }
					next
				}
				{ print }
				END { if (!seen) print "hosts: files dns" }
			' /etc/nsswitch.conf
		else
			printf 'hosts: files dns\n'
		fi
	} >"$out" || die "cannot write $out"
}

# ruleset <output>: default-deny, the tunnel and loopback accepted, and the tap
# only for the packets the WireGuard socket marked.
#
# The tap rule is the load-bearing one. The stack gives the namespace a
# connected route to 10.0.2.0/24, so without it the payload could reach the
# stack's gateway (10.0.2.2, the host's loopback) and its DNS proxy (10.0.2.3),
# which is an egress path around the tunnel and a resolver leak.
#
# Input is accepted from all three: the decapsulated replies arrive on the
# tunnel and the encapsulated ones on the tap. Nothing can be sent by way of
# the input hook, so accepting it is not a hole.
render_ruleset() {
	local out=$1
	cat >"$out" <<EOF || die "cannot write $out"
table inet vpnwrap {
	chain output {
		type filter hook output priority filter; policy drop;
		oifname "lo" accept
		oifname "$VPNWRAP_INTERFACE" accept
		oifname "$VPNWRAP_TAP" meta mark $VPNWRAP_MARK accept
	}
	chain input {
		type filter hook input priority filter; policy drop;
		iifname "lo" accept
		iifname "$VPNWRAP_INTERFACE" accept
		iifname "$VPNWRAP_TAP" accept
	}
	chain forward {
		type filter hook forward priority filter; policy drop;
	}
}
EOF
}

# The hand-off (design.md §6.2, invariant 1). No uid change: inside the user
# namespace the caller's uid is 0, which is what keeps their files readable.
# Clearing the bounding set is the load-bearing part: a uid-0 process would
# otherwise regain capabilities on exec.
drop_caps() {
	setpriv --bounding-set=-all --inh-caps=-all --ambient-caps=-all \
		--no-new-privs -- "$@"
}
