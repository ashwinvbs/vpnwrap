#!/usr/bin/env bash
# vpn-provisioner/tests/pia.sh: the PIA provider against a stub API.
#
# The provider is the only thing that turns a public key into an identity, and
# the deployed invocation has no overrides: it runs the script with systemd's
# CREDENTIALS_DIRECTORY/STATE_DIRECTORY and talks to the real API through
# `curl`. This test replaces the network, not the script: a stub `curl` on PATH
# answers the token, server-list and addKey calls.
#
#   bash vpn-provisioner/tests/pia.sh <the pia provider directory>

set -uo pipefail

provider_dir=${1:?usage: pia.sh <the pia provider directory>}
provider=$provider_dir/provisioner
[[ -r $provider ]] || {
	printf 'pia: no provider at %s\n' "$provider" >&2
	exit 1
}

KEY=MDEyMzQ1Njc4OWFiY2RlZmdoaWprbG1ub3BxcnN0dXY=

tmp=$(mktemp -d "${TMPDIR:-/tmp}/vpnwrap-pia-test.XXXXXXXX") || exit 1
trap 'rm -rf -- "$tmp"' EXIT

creds=$tmp/creds
state=$tmp/state
stub_log=$tmp/requests
stderr=$tmp/stderr
mkdir -p "$creds" "$state" "$tmp/bin"
printf 'user:password\n' >"$creds/pia"

cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -uo pipefail
out=
url=
while (($#)); do
	case $1 in
	--output)
		out=$2
		shift 2
		;;
	--stderr | --write-out | --connect-timeout | --max-time | --max-filesize | --cacert | --connect-to | --data-urlencode | --proto)
		shift 2
		;;
	--silent | --show-error | --ipv4 | --get)
		shift
		;;
	https://*)
		url=$1
		shift
		;;
	*)
		shift
		;;
	esac
done
printf '%s\n' "$url" >>"${STUB_LOG:-/dev/null}"
case $url in
*/token)
	body=${STUB_TOKEN_BODY:-'{"token":"test-token"}'}
	code=${STUB_TOKEN_STATUS:-200}
	;;
*serverlist*)
	body=${STUB_SERVERS_BODY:-'{"regions":[{"servers":{"wg":[{"ip":"192.0.2.10","cn":"test-server.example"}]}}]}'}
	code=${STUB_SERVERS_STATUS:-200}
	;;
*:1337/addKey)
	if [[ ${STUB_ADDKEY_FIRST_401:-} == 1 && ! -e ${STUB_ADDKEY_401_MARK:-/nonexistent} ]]; then
		: >"$STUB_ADDKEY_401_MARK"
		body=
		code=401
	else
		body=${STUB_ADDKEY_BODY:-"{\"status\":\"OK\",\"peer_ip\":\"10.64.0.2\",\"server_key\":\"${STUB_KEY:-}\",\"server_port\":51820,\"server_ip\":\"192.0.2.10\",\"dns_servers\":[\"10.0.0.243\"]}"}
		code=${STUB_ADDKEY_STATUS:-200}
	fi
	;;
*)
	body=
	code=500
	;;
esac
if [[ -n $out ]]; then
	printf '%s\n' "$body" >"$out"
fi
printf '%s' "$code"
CURL
# The stub runs from the build sandbox, where /usr/bin/env does not exist.
sed -i "1s|^#!.*|#!$(command -v bash)|" "$tmp/bin/curl"
chmod 755 "$tmp/bin/curl"

stdout=
rc=
run() {
	: >"$stub_log"
	stdout=$(PATH="$tmp/bin:$PATH" \
		CREDENTIALS_DIRECTORY="$creds" STATE_DIRECTORY="$state" \
		STUB_LOG="$stub_log" STUB_KEY="$KEY" \
		bash "$provider" <<<"$KEY" 2>"$stderr")
	rc=$?
}

reset_state() {
	rm -rf -- "$state"
	mkdir -p "$state"
	unset STUB_TOKEN_STATUS STUB_TOKEN_BODY STUB_ADDKEY_STATUS STUB_ADDKEY_BODY
	unset STUB_ADDKEY_FIRST_401 STUB_ADDKEY_401_MARK
	export STUB_TOKEN_STATUS=200 STUB_ADDKEY_STATUS=200
}

fail() {
	printf 'pia: %s\n' "$*" >&2
	exit 1
}

expect_status() {
	[[ $rc == "$1" ]] || fail "expected exit $1, got $rc: $(cat "$stderr")"
}

expect_contains() {
	[[ $stdout == *"$1"* ]] || fail "missing '$1' in the fragment: $stdout"
}

expect_stderr() {
	grep -q -- "$1" "$stderr" || fail "missing '$1' in stderr: $(cat "$stderr")"
}

token_mints() {
	grep -c '/token$' "$stub_log" || true
}

addkey_calls() {
	grep -c ':1337/addKey$' "$stub_log" || true
}

# --- the happy path ----------------------------------------------------------

reset_state
run
expect_status 0
expect_contains 'Address = 10.64.0.2/32'
expect_contains 'MTU = 1420'
expect_contains 'DNS = 10.0.0.243'
expect_contains "PublicKey = $KEY"
expect_contains 'Endpoint = 192.0.2.10:51820'
expect_contains 'AllowedIPs = 0.0.0.0/0'
[[ -s $state/token ]] || fail "no token cache after a successful mint"
[[ $(token_mints) == 1 ]] || fail "expected one token mint, got $(token_mints)"

# The cache is reused: the next request mints nothing.
run
expect_status 0
[[ $(token_mints) == 0 ]] || fail "the token was minted again despite the cache"

# --- the token endpoint ------------------------------------------------------

reset_state
export STUB_TOKEN_STATUS=401
run
expect_status 10
expect_stderr 'rejected the credentials'
[[ ! -e $state/token ]] || fail "a token was cached after a 401"

reset_state
export STUB_TOKEN_STATUS=429
run
expect_status 10
[[ -s $state/cooldown ]] || fail "a 429 left no cooldown"
export STUB_TOKEN_STATUS=200
run
expect_status 10
expect_stderr 'cooling down'
[[ $(token_mints) == 0 ]] || fail "the cooldown still called the token endpoint"

# --- the registration --------------------------------------------------------

# A 401 on addKey means the token expired: clear it, mint once, retry once.
reset_state
export STUB_ADDKEY_FIRST_401=1
export STUB_ADDKEY_401_MARK=$tmp/401-mark
rm -f -- "$STUB_ADDKEY_401_MARK"
run
expect_status 0
expect_contains 'Address = 10.64.0.2/32'
[[ $(token_mints) == 2 ]] || fail "expected a re-mint after the 401, got $(token_mints)"
[[ $(addkey_calls) == 2 ]] || fail "expected a retry after the 401, got $(addkey_calls)"

# A refused key is definite, and the token never reaches stderr.
reset_state
export STUB_ADDKEY_BODY='{"status":"ERROR","message":"bad key"}'
run
expect_status 10
expect_stderr 'bad key'
grep -q 'test-token' "$stderr" && fail "the token reached stderr"

# --- the secret --------------------------------------------------------------

reset_state
rm -f -- "$creds/pia"
run
expect_status 10
expect_stderr 'no credentials for pia'

printf 'pia: ok\n'
