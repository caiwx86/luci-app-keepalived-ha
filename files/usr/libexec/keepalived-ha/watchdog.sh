#!/bin/sh
# SPDX-License-Identifier: MIT
# Supervised side-keeper: peer liveness, firewall re-assert, VIP self-heal,
# optional split-brain detection. It never manages VRRP state itself.
#
# Safety rules:
#  - configuration is re-read every loop, so a reload is picked up here too
#  - self-heal only runs while our keepalived is alive and the state is fresh
#  - VIPs are re-added per instance, never blindly

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"
. "$KA_LIBEXEC/fw.sh"

ka_lock watchdog || { ka_log warn "another watchdog is already running"; exit 0; }

INTERVAL=10
tick=0

ka_log notice "watchdog started"

while :; do
	tick=$((tick + 1))

	INTERVAL=$(ka_cfg general watchdog_interval 10)
	case "$INTERVAL" in ''|*[!0-9]*) INTERVAL=10 ;; esac
	[ "$INTERVAL" -ge 5 ] && [ "$INTERVAL" -le 60 ] || INTERVAL=10
	PEER_IP=$(ka_cfg general peer_ip "")
	SPLIT=$(ka_cfg general splitbrain_detect 0)

	# --- peer liveness (cached for the UI) --------------------------------
	if [ -n "$PEER_IP" ]; then
		if ping -c 1 -W 1 -n -q "$PEER_IP" >/dev/null 2>&1; then
			ka_flag_set peer_alive 1
		else
			ka_flag_set peer_alive 0
		fi
	fi

	# --- firewall re-assert (every 6 ticks) -------------------------------
	if [ $((tick % 6)) -eq 0 ]; then
		ka_nft_present || ka_nft_assert || ka_log warn "could not restore the VRRP firewall rule"
	fi

	# --- VIP self-heal, per instance --------------------------------------
	if ka_keepalived_running && [ -f "$KA_STATE_DIR/instances" ]; then
		while IFS='|' read -r _name _iface _vip _vrid _prio _prefix; do
			if [ -z "$_name" ] || [ -z "$_vip" ] || [ -z "$_iface" ]; then
				continue
			fi
			[ "$(ka_state_get "$_name")" = "MASTER" ] || continue

			# A state file older than 60s means keepalived is restarting or
			# gone: never re-add a VIP on stale information.
			_age=$(ka_state_since "$_name")
			[ "$_age" -le 60 ] || continue

			_miss_file="$KA_STATE_DIR/miss.$_name"
			if ka_vip_bound "$_vip" "$_iface"; then
				rm -f "$_miss_file" 2>/dev/null
				continue
			fi

			_miss=$(cat "$_miss_file" 2>/dev/null || echo 0)
			case "$_miss" in ''|*[!0-9]*) _miss=0 ;; esac
			_miss=$((_miss + 1))
			printf '%s\n' "$_miss" | ka_write_atomic "$_miss_file" 2>/dev/null

			ka_log warn "MASTER without VIP $_vip on $_iface ($_miss/3)"
			if [ "$_miss" -ge 3 ]; then
				case "$_prefix" in ''|*[!0-9]*) _prefix=24 ;; esac
				if ip addr add "$_vip/$_prefix" dev "$_iface" 2>/dev/null; then
					ka_log err "re-added missing VIP $_vip to $_iface"
				fi
				rm -f "$_miss_file" 2>/dev/null
			fi
		done < "$KA_STATE_DIR/instances"
	fi

	# --- optional split-brain detection -----------------------------------
	_iface=$(ka_cfg general interface br-lan)
	if ka_bool "$SPLIT" && command -v tcpdump >/dev/null 2>&1 && ka_keepalived_running; then
		_seen=$(timeout 4 tcpdump -i "$_iface" -nn -c 2 vrrp 2>/dev/null | awk '/IP/ {print $3}' | head -n 2)
		_own=$(ka_iface_ips "$_iface" 4 | tr '\n' ' ')
		_foreign=0
		for src in $_seen; do
			case " $_own " in
				*" $src "*) ;;
				*) _foreign=1 ;;
			esac
		done
		if [ "$_foreign" = "1" ]; then
			ka_flag_set splitbrain 1
			ka_log err "split-brain suspected: VRRP advertisements from a foreign master"
		else
			ka_flag_set splitbrain 0
		fi
	fi

	sleep "$INTERVAL"
done
