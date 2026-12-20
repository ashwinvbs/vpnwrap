# shellcheck shell=bash
# rewrite.sh: the fragment rewrite the child applies before wg-quick.
#
#   rewrite_config <configuration> <output>
#
# Routing and the resolver are the sandbox's business, not the fragment's.
# wg-quick's default (`Table = auto`) installs policy routing and an fwmark of
# its own, which would take the encapsulated packets out of the mark the
# firewall trusts; its `DNS=` writes the host's resolver through resolvconf.
# So `Table = off` is forced into [Interface] and `Table=`/`DNS=` are dropped.
#
# Returns non-zero when the fragment has no [Interface] section; the caller
# turns that into a failure.

rewrite_config() {
	local config=$1 out=$2
	awk '
		/^[[:space:]]*\[/ {
			section = tolower($0)
			gsub(/[[:space:]]/, "", section)
			print
			if (section == "[interface]" && !added) { print "Table = off"; added = 1 }
			next
		}
		section == "[interface]" {
			line = tolower($0)
			gsub(/[[:space:]]/, "", line)
			if (line ~ /^(table|dns)=/) next
		}
		{ print }
		END { exit !added }
	' "$config" >"$out"
}
