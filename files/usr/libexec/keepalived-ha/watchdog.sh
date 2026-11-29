#!/bin/sh
# SPDX-License-Identifier: MIT
# Supervised side-keeper: peer liveness, firewall re-assert, VIP self-heal,
# optional split-brain detection. It never manages VRRP state itself.

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

INTERVAL=$(ka_cfg general watchdog_interval 10)
case "$INTERVAL" in ''|*[!0-9]*) INTERVAL=10 ;; esac
[ "$INTERVAL" -ge 5 ] && [ "$INTERVAL" -le 60 ] || INTERVAL=10

ka_lock watchdog || { ka_log warn "another watchdog is already running"; exit 0; }

IFACE=$(ka_cfg general interface br-lan)
PEER_IP=$(ka_cfg general peer_ip "")
VIP=$(ka_cfg general vip "")
VIP_PREFIX=$(ka_cfg general vip_prefix 24)
SPLIT=$(ka_cfg general splitbrain_detect 0)

miss_counter=0
tick=0

ka_log notice "watchdog started (interval $INTERVAL s)"

while :; do
	tick=$((tick + 1))

	# --- peer liveness (cached for the UI) --------------------------------
	if [ -n "$PEER_IP" ]; then
		if ping -c 1 -W 1 -n -q "$PEER_IP" >/dev/null 2>&1; then
			ka_flag_set peer_alive 1
		else
			ka_flag_set peer_alive 0
		fi
	fi

	# --- firewall re-assert (every 6 ticks) -------------------------------
	if [ $((tick % 6)) -eq 0 ] && command -v nft >/dev/null 2>&1; then
		if ! nft list ruleset 2>/dev/null | grep -q 'ip protocol 112'; then
			if nft insert rule inet fw4 input ip protocol 112 accept 2>/dev/null; then
				ka_log warn "firewall lost the VRRP rule, re-added it"
			fi
		fi
	fi

	# --- VIP self-heal for the primary instance ---------------------------
	state=$(ka_state_get "$(ka_cfg general instance_name VI_LAN)")
	if [ "$state" = "MASTER" ] && [ -n "$VIP" ]; then
		if ka_vip_bound "$VIP" "$IFACE"; then
			miss_counter=0
		else
			miss_counter=$((miss_counter + 1))
			ka_log warn "MASTER without VIP ($miss_counter/3)"
			if [ "$miss_counter" -ge 3 ]; then
				if ip addr add "$VIP/$VIP_PREFIX" dev "$IFACE" 2>/dev/null; then
					ka_log err "re-added missing VIP $VIP to $IFACE"
				fi
				miss_counter=0
			fi
		fi
	fi

	# --- optional split-brain detection -----------------------------------
	if ka_bool "$SPLIT" && [ "$state" = "MASTER" ] && command -v tcpdump >/dev/null 2>&1; then
		seen=$(timeout 4 tcpdump -i "$IFACE" -nn -c 2 vrrp 2>/dev/null | awk '/IP/ {print $3}' | head -n 2)
		own=$(ka_iface_ips "$IFACE" 4 | tr '\n' ' ')
		foreign=0
		for src in $seen; do
			case " $own " in
				*" $src "*) ;;
				*) foreign=1 ;;
			esac
		done
		if [ "$foreign" = "1" ]; then
			ka_flag_set splitbrain 1
			ka_log err "split-brain suspected: VRRP advertisements from a foreign master"
		else
			ka_flag_set splitbrain 0
		fi
	fi

	sleep "$INTERVAL"
done
