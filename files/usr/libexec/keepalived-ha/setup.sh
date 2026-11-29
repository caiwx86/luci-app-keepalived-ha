#!/bin/sh
# SPDX-License-Identifier: MIT
# One-shot host preparation: sysctl + VRRP firewall table.
# Idempotent; safe to run on every service start.

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"
. "$KA_LIBEXEC/fw.sh"

[ -n "$KA_SYSCTL_FILE" ] || KA_SYSCTL_FILE="/etc/sysctl.d/90-keepalived-ha.conf"
SYSCTL_FILE="$KA_SYSCTL_FILE"

ka_ensure_dir "$KA_STATE_DIR"
ka_ensure_dir "$(dirname "$KA_GEN_CONF")"

# ------------------------------------------------------------------ sysctl --
build_sysctl() {
	printf 'net.ipv4.ip_nonlocal_bind=1\n'
	if ka_bool "$(ka_cfg general anti_rp_filter 1)"; then
		_ifs=$(ka_cfg general interface br-lan)
		if [ -f "$KA_STATE_DIR/instances" ]; then
			_ifs="$_ifs $(awk -F'|' '{print $2}' "$KA_STATE_DIR/instances" 2>/dev/null | sort -u | tr '\n' ' ')"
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
ka_nft_assert || ka_log warn "could not install the VRRP firewall rules"

ka_log notice "host preparation done"
exit 0
