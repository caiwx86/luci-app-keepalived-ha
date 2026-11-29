#!/bin/sh
# SPDX-License-Identifier: MIT
# Text diagnostics for the LuCI page and for support requests.

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

section() { printf '\n== %s ==\n' "$1"; }

section "service"
if ka_keepalived_running; then
	printf 'keepalived: running\n'
	pgrep -f "keepalived.*$KA_GEN_CONF" 2>/dev/null | head -n 3
else
	printf 'keepalived: not running\n'
fi

section "generated configuration"
printf 'path: %s\n' "$KA_GEN_CONF"
if [ -f "$KA_GEN_CONF" ]; then
	printf 'lines: %s\n' "$(wc -l < "$KA_GEN_CONF")"
	if command -v keepalived >/dev/null 2>&1; then
		if keepalived -t -f "$KA_GEN_CONF" >/dev/null 2>&1; then
			printf 'keepalived -t: ok\n'
		else
			printf 'keepalived -t: FAILED\n'
			keepalived -t -f "$KA_GEN_CONF" 2>&1 | tail -n 5
		fi
	fi
else
	printf 'missing: run /etc/init.d/keepalived-ha restart\n'
fi

section "interfaces"
IFACE=$(ka_cfg general interface br-lan)
ip -o addr show dev "$IFACE" 2>/dev/null | sed 's/  */ /g' | cut -c1-120
printf 'VIP: %s\n' "$(ka_cfg general vip "")"
if ka_vip_bound "$(ka_cfg general vip "")" "$IFACE"; then
	printf 'VIP bound: yes\n'
else
	printf 'VIP bound: no\n'
fi

section "states"
if [ -f "$KA_STATE_DIR/instances" ]; then
	while IFS='	' read -r n i v r p; do
		printf '%s: %s (since %ss) iface=%s vip=%s vrid=%s prio=%s\n' \
			"$n" "$(ka_state_get "$n")" "$(ka_state_since "$n")" "$i" "$v" "$r" "$p"
	done < "$KA_STATE_DIR/instances"
else
	printf 'no instance metadata yet\n'
fi

section "peer"
printf 'peer: %s alive=%s\n' "$(ka_cfg general peer_ip "")" "$(ka_flag_get peer_alive)"
if ping -c 2 -W 1 -n -q "$(ka_cfg general peer_ip "")" >/dev/null 2>&1; then
	printf 'ping: ok\n'
else
	printf 'ping: fail\n'
fi

section "firewall"
if command -v nft >/dev/null 2>&1; then
	if nft list ruleset 2>/dev/null | grep -Eq 'protocol 112|nexthdr 112'; then
		nft list ruleset 2>/dev/null | grep -E 'protocol 112|nexthdr 112' | head -n 4
	else
		printf 'VRRP rule: MISSING\n'
	fi
else
	printf 'nft: not available\n'
fi

section "sysctl"
sysctl net.ipv4.ip_nonlocal_bind 2>/dev/null
printf 'rp_filter(%s): ' "$IFACE"
cat "/proc/sys/net/ipv4/conf/$IFACE/rp_filter" 2>/dev/null || printf 'unknown\n'

section "recent log"
logread 2>/dev/null | grep -i 'keepalived' | tail -n 15
exit 0
