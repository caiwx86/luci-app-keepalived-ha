#!/bin/sh
# SPDX-License-Identifier: MIT
# One-shot host preparation: sysctl + VRRP firewall table.
# Idempotent; safe to run on every service start.

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"
. "$KA_LIBEXEC/fw.sh"

SYSCTL_FILE="/etc/sysctl.d/90-keepalived-ha.conf"
RP_FILTER_DIR="/proc/sys/net/ipv4/conf"

ka_ensure_dir "$KA_STATE_DIR"
ka_ensure_dir "$(dirname "$KA_GEN_CONF")"

# keepalived refuses scripts when any directory in their path is not owned by
# root (security check). Some vendor images ship / and /usr owned by the build
# user (e.g. 502), which would silently disable health tracking.
for _d in / /usr; do
	_uid=$(stat -c %u "$_d" 2>/dev/null)
	if [ -n "$_uid" ] && [ "$_uid" != "0" ]; then
		if chown root:root "$_d" 2>/dev/null; then
			ka_log warn "fixed ownership of $_d (was uid $_uid); keepalived needs root owned paths"
		else
			ka_log err "$_d is owned by uid $_uid and cannot be chowned; health scripts may be rejected"
		fi
	fi
done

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

rp_ifaces() {
	_ifs=$(ka_cfg general interface br-lan)
	if [ -f "$KA_STATE_DIR/instances" ]; then
		_ifs="$_ifs $(awk -F'|' '{print $2}' "$KA_STATE_DIR/instances" 2>/dev/null | sort -u | tr '\n' ' ')"
	fi
	for _i in $_ifs; do printf '%s\n' "$_i"; done | sort -u
}

# Remember the original rp_filter value before loosening it, so turning the
# option off can restore it without a reboot.
rp_apply() {
	for _i in $(rp_ifaces); do
		[ -n "$_i" ] || continue
		_f="$RP_FILTER_DIR/$_i/rp_filter"
		[ -f "$_f" ] || continue
		_saved="$KA_STATE_DIR/rp_filter.$_i"
		[ -f "$_saved" ] || cat "$_f" > "$_saved" 2>/dev/null
		sysctl -w "net.ipv4.conf.$_i.rp_filter=2" >/dev/null 2>&1
	done
}

rp_restore() {
	for _s in "$KA_STATE_DIR"/rp_filter.*; do
		[ -f "$_s" ] || continue
		_i=$(basename "$_s" | sed 's/^rp_filter\.//')
		_v=$(cat "$_s" 2>/dev/null)
		if [ -n "$_v" ]; then
			sysctl -w "net.ipv4.conf.$_i.rp_filter=$_v" >/dev/null 2>&1
		fi
		rm -f "$_s"
	done
}

if command -v sysctl >/dev/null 2>&1; then
	build_sysctl | ka_write_atomic "$SYSCTL_FILE" 2>/dev/null
	sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || ka_log warn "sysctl -p failed"
	if ka_bool "$(ka_cfg general anti_rp_filter 1)"; then
		rp_apply
	else
		rp_restore
	fi
fi

# ---------------------------------------------------------------- firewall --
ka_nft_assert || ka_log warn "could not install the VRRP firewall rules"

ka_log notice "host preparation done"
exit 0
