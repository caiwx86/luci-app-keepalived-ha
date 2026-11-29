#!/bin/sh
# SPDX-License-Identifier: MIT
# Dedicated nftables table for VRRP.
#
# We deliberately do NOT use /etc/nftables.d/*.nft: fw4 includes those files
# inside its own "table inet fw4" *before* declaring its chains, so a bare
# "chain input { ... }" snippet makes fw4 fail with "File exists" and the
# router boots without firewall. A separate table is independent of fw4
# internals and survives "flush table inet fw4".

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

NFT_TABLE="keepalived_ha"

# nft renders protocol 112 as "vrrp" when /etc/protocols knows the name,
# so always match both spellings.
ka_nft_present() {
	command -v nft >/dev/null 2>&1 || return 1
	nft list table inet "$NFT_TABLE" >/dev/null 2>&1 || return 1
	nft list chain inet "$NFT_TABLE" input 2>/dev/null | grep -Eq 'protocol (112|vrrp)'
}

ka_nft_assert() {
	command -v nft >/dev/null 2>&1 || return 0

	if ! nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
		nft add table inet "$NFT_TABLE" 2>/dev/null || return 1
	fi

	if ! nft list chain inet "$NFT_TABLE" input >/dev/null 2>&1; then
		nft add chain inet "$NFT_TABLE" input \
			'{ type filter hook input priority -10; policy accept; }' 2>/dev/null || return 1
	fi

	if ! nft list chain inet "$NFT_TABLE" input 2>/dev/null | grep -Eq 'protocol (112|vrrp)'; then
		nft add rule inet "$NFT_TABLE" input ip protocol 112 accept 2>/dev/null || return 1
	fi

	if ! nft list chain inet "$NFT_TABLE" input 2>/dev/null | grep -Eq 'nexthdr (112|vrrp)'; then
		nft add rule inet "$NFT_TABLE" input ip6 nexthdr 112 accept 2>/dev/null
	fi

	return 0
}

# Executed directly (firewall hotplug, init) -> assert the rules.
case "$0" in
	*/fw.sh) ka_nft_assert ;;
esac
