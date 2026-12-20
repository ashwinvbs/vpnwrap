#!/usr/bin/env bash
# sandbox/tests/rewrite.sh: the fragment rewrite, without a namespace.
#
# The child forces `Table = off` and drops `Table=`/`DNS=` from [Interface]
# before wg-quick sees the fragment. This exercises that transformation alone.
#
#   bash sandbox/tests/rewrite.sh <path to rewrite.sh>

set -uo pipefail

rewrite=${1:?usage: rewrite.sh <path to rewrite.sh>}
# shellcheck disable=SC1090 # the path is the argument
. "$rewrite"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/vpnwrap-rewrite.XXXXXXXX") || exit 1
trap 'rm -rf -- "$tmp"' EXIT

fail() {
	printf 'rewrite: %s\n' "$*" >&2
	exit 1
}

cat >"$tmp/in.conf" <<'EOF'
# a provider fragment
[Interface]
Address = 10.0.0.2/32
MTU = 1420
DNS = 10.0.0.243,10.0.0.242
Table = auto
PostUp = echo %i

[Peer]
PublicKey = 6O3bdptXQc1QpRwUwuKyc152VNm8xRbDg1ha5t8Sqx4=
Endpoint = 192.0.2.1:51820
AllowedIPs = 0.0.0.0/0
EOF

rewrite_config "$tmp/in.conf" "$tmp/out.conf" || fail "a valid fragment was rejected"

cat >"$tmp/expected.conf" <<'EOF'
# a provider fragment
[Interface]
Table = off
Address = 10.0.0.2/32
MTU = 1420
PostUp = echo %i

[Peer]
PublicKey = 6O3bdptXQc1QpRwUwuKyc152VNm8xRbDg1ha5t8Sqx4=
Endpoint = 192.0.2.1:51820
AllowedIPs = 0.0.0.0/0
EOF

diff -u "$tmp/expected.conf" "$tmp/out.conf" ||
	fail "the rewrite changed more than Table= and DNS="

printf '[Peer]\nPublicKey = 6O3bdptXQc1QpRwUwuKyc152VNm8xRbDg1ha5t8Sqx4=\n' >"$tmp/peer.conf"
if rewrite_config "$tmp/peer.conf" "$tmp/peer.out"; then
	fail "a fragment without [Interface] was accepted"
fi

printf 'rewrite: ok\n'
