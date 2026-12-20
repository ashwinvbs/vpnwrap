# shellcheck shell=bash
# Shared shell for the sandbox: the fragment parser and logging.
#
# Sourced by bin/vpnwrap-sandbox, libexec/vpnwrap/namespace and
# libexec/vpnwrap/sandbox. Nothing here talks to the network, and nothing here
# knows that a provisioner exists.

# shellcheck disable=SC2034 # used by the scripts that source this file

# Where the rest of the sandbox tree lives: this file's directory.
VPNWRAP_LIBEXEC=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

# The tunnel's interface, and so the name of the wg-quick file: wg-quick takes
# the interface name from the file name.
VPNWRAP_INTERFACE=vpnwrap0
# The userspace stack's interface inside the namespace.
VPNWRAP_TAP=tap0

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
