#!/bin/sh
# SPDX-License-Identifier: MIT
# One-shot host preparation: sysctl, firewall, runtime directories.
# Idempotent; safe to run on every service start.

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

[ -n "$KA_SYSCTL_FILE" ] || KA_SYSCTL_FILE="/etc/sysctl.d/90-keepalived-ha.conf"
[ -n "$KA_NFT_FILE" ] || KA_NFT_FILE="/etc/nftables.d/30-keepalived-ha-vrrp.nft"
SYSCTL_FILE="$KA_SYSCTL_FILE"
NFT_FILE="$KA_NFT_FILE"

ka_ensure_dir "$KA_STATE_DIR"
ka_ensure_dir "$(dirname "$KA_GEN_CONF")"

# ------------------------------------------------------------------ sysctl --
build_sysctl() {
	printf 'net.ipv4.ip_nonlocal_bind=1\n'
	if ka_bool "$(ka_cfg general anti_rp_filter 1)"; then
		_ifs=$(ka_cfg general interface br-lan)
		if [ -f "$KA_STATE_DIR/instances" ]; then
			_ifs="$_ifs $(awk -F'	' '{print $2}' "$KA_STATE_DIR/instances" 2>/dev/null | sort -u | tr '\n' ' ')"
		fi
		for _i in $_ifs; do
			[ -n "$_i" ] || continue
			printf 'net.ipv4.conf.%s.rp_filter=2\n' "$_i"
		done
	fi
}

if command -v sysctl >/dev/null 2>&1; then
	build_sysctl | ka_write_atomic "$SYSCTL_FILE" 2>/dev/null
	sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || ka_log warn "sysctl -p failed"
fi

# ---------------------------------------------------------------- firewall --
# fw4 includes /etc/nftables.d/*.nft inside "table inet fw4", so a bare chain
# block appends rules to the existing chain and survives firewall reloads.
if ka_ensure_dir "$(dirname "$NFT_FILE")"; then
	{
		printf '# luci-app-keepalived-ha: allow VRRP (IP protocol 112)\n'
		printf 'chain input {\n'
		printf '\tip protocol 112 accept\n'
		printf '\tip6 nexthdr 112 accept\n'
		printf '}\n'
	} | ka_write_atomic "$NFT_FILE" 2>/dev/null
fi

# Runtime fallback: the include is only honoured after the next fw4 reload.
if command -v nft >/dev/null 2>&1; then
	if ! nft list ruleset 2>/dev/null | grep -q 'ip protocol 112'; then
		nft insert rule inet fw4 input ip protocol 112 accept 2>/dev/null \
			|| ka_log warn "could not add the VRRP firewall rule at runtime"
	fi
	if ! nft list ruleset 2>/dev/null | grep -q 'ip6 nexthdr 112'; then
		nft insert rule inet fw4 input ip6 nexthdr 112 accept 2>/dev/null
	fi
fi

ka_log notice "host preparation done"
exit 0
