#!/bin/sh
# SPDX-License-Identifier: MIT
# Emit machine readable status for the LuCI page.

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

js() { printf '"%s"' "$(ka_json_escape "$1")"; }

num_or_zero() {
	case "$1" in
		''|*[!0-9]*) printf '0' ;;
		*) printf '%s' "$1" ;;
	esac
}

RUNNING=false
ka_keepalived_running && RUNNING=true

ROLE=$(ka_cfg general role main)
UNICAST_JSON=$(ka_bool "$(ka_cfg general unicast 0)" && echo true || echo false)
PEER_IP=$(ka_cfg general peer_ip "")

PEER_ALIVE=null
PEER_TS=0
if [ -f "$KA_STATE_DIR/peer_alive" ]; then
	read -r PEER_TS PEER_STATE < "$KA_STATE_DIR/peer_alive" 2>/dev/null
	case "$PEER_STATE" in
		1) PEER_ALIVE=true ;;
		0) PEER_ALIVE=false ;;
	esac
fi
PEER_TS=$(num_or_zero "$PEER_TS")
PEER_AGE=0
if [ "$PEER_TS" -gt 0 ]; then
	NOW=$(ka_now)
	[ "$NOW" -ge "$PEER_TS" ] && PEER_AGE=$((NOW - PEER_TS))
fi

CHK_OK=null
CHK_TS=0
CHK_DETAIL=""
if [ -f "$KA_STATE_DIR/checks" ]; then
	_v=$(sed -n 's/^ok=//p' "$KA_STATE_DIR/checks" | head -n1)
	CHK_TS=$(sed -n 's/^ts=//p' "$KA_STATE_DIR/checks" | head -n1)
	CHK_DETAIL=$(sed -n 's/^detail=//p' "$KA_STATE_DIR/checks" | head -n1)
	case "$_v" in 0) CHK_OK=true ;; 1) CHK_OK=false ;; esac
fi
CHK_TS=$(num_or_zero "$CHK_TS")

. "$KA_LIBEXEC/fw.sh"
FW=false
ka_nft_present && FW=true

SB=false
[ "$(ka_flag_get splitbrain)" = "1" ] && SB=true

INST_JSON=""
if [ -f "$KA_STATE_DIR/instances" ]; then
	while IFS='|' read -r iname iifc ivip ivrid iprio _; do
		[ -n "$iname" ] || continue
		ivrid=$(num_or_zero "$ivrid")
		iprio=$(num_or_zero "$iprio")
		istate=$(ka_state_get "$iname")
		[ -n "$istate" ] || istate="UNKNOWN"
		isince=$(num_or_zero "$(ka_state_since "$iname")")
		ibound=false
		[ -n "$ivip" ] && ka_vip_bound "$ivip" "$iifc" && ibound=true
		[ -n "$INST_JSON" ] && INST_JSON="$INST_JSON,"
		INST_JSON="$INST_JSON{\"name\":$(js "$iname"),\"interface\":$(js "$iifc"),\"vip\":$(js "$ivip"),\"vrid\":$ivrid,\"priority\":$iprio,\"state\":$(js "$istate"),\"since\":$isince,\"bound\":$ibound}"
	done < "$KA_STATE_DIR/instances"
fi

GENCONF_MTIME=$(stat -c %Y "$KA_GEN_CONF" 2>/dev/null || stat -f %m "$KA_GEN_CONF" 2>/dev/null || echo 0)
GENCONF_MTIME=$(num_or_zero "$GENCONF_MTIME")

# First static IPv4 address of the HA interface, e.g. 10.0.10.2/24. Keepalived
# owned addresses (proto keepalived) are skipped, they are the VIP itself.
_IFACE=$(ka_cfg general interface br-lan)
SUBNET=$(ip -4 -o addr show dev "$_IFACE" 2>/dev/null | grep -v 'proto keepalived' | awk '{print $4}' | head -n 1)

printf '{'
printf '"version":%s,' "$(js "$KA_VERSION")"
printf '"ts":%s,' "$(ka_now)"
printf '"service":{"running":%s,"genconf":%s,"genconf_mtime":%s},' "$RUNNING" "$(js "$KA_GEN_CONF")" "$GENCONF_MTIME"
printf '"config":{"role":%s,"unicast":%s,"peer_ip":%s,"vip":%s,"interface":%s,"subnet":%s},' \
	"$(js "$ROLE")" "$UNICAST_JSON" "$(js "$PEER_IP")" \
	"$(js "$(ka_cfg general vip "")")" "$(js "$_IFACE")" "$(js "$SUBNET")"
printf '"peer":{"ip":%s,"alive":%s,"age":%s},' "$(js "$PEER_IP")" "$PEER_ALIVE" "$PEER_AGE"
printf '"checks":{"ok":%s,"ts":%s,"detail":%s},' "$CHK_OK" "$CHK_TS" "$(js "$CHK_DETAIL")"
printf '"firewall":{"vrrp":%s},' "$FW"
printf '"splitbrain":%s,' "$SB"
printf '"instances":[%s]' "$INST_JSON"
printf '}\n'
exit 0
