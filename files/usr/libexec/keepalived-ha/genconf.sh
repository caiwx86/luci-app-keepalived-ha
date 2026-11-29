#!/bin/sh
# SPDX-License-Identifier: MIT
# Generate the keepalived configuration from UCI.
# Usage: genconf.sh [--stdout|--check]
#   --stdout  print configuration instead of writing it
#   --check   validate only, do not write anything
# Exit codes: 0 ok, 1 invalid configuration, 2 internal error.

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

KA_SCRIPTS="/usr/libexec/keepalived-ha"


MODE="write"
case "$1" in
	--stdout) MODE="stdout" ;;
	--check)  MODE="check" ;;
	'')       ;;
	*)        ka_die "unknown argument: $1" ;;
esac

ERRORS=0
IFACE_ERRORS=0
err()  { ka_log err  "$*"; ERRORS=$((ERRORS + 1)); }
iface_err() { ka_log err "$*"; ERRORS=$((ERRORS + 1)); IFACE_ERRORS=$((IFACE_ERRORS + 1)); }
warn() { ka_log warn "$*"; }

# need_int <label> <value> <min> <max>
need_int() {
	case "$2" in
		''|*[!0-9]*) err "$1 must be an integer (got '$2')"; return 1 ;;
	esac
	if [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
		err "$1 must be between $3 and $4 (got '$2')"
		return 1
	fi
	return 0
}

# --------------------------------------------------------------- settings ---
ROLE=$(ka_cfg general role main)
case "$ROLE" in
	main|peer) ;;
	*) err "general.role must be main or peer (got '$ROLE')"; ROLE="main" ;;
esac

IFACE=$(ka_cfg general interface br-lan)
VIP=$(ka_cfg general vip "")
VIP_PREFIX=$(ka_cfg general vip_prefix 24)
VIP6=$(ka_cfg general vip6 "")
VIP6_PREFIX=$(ka_cfg general vip6_prefix 64)
# The UI hides the IPv6 fields behind a switch; keep accepting old configs
# that only carry a vip6 value.
IPV6_ENABLED=$(ka_cfg general ipv6 "")
if [ -z "$IPV6_ENABLED" ]; then
	if [ -n "$VIP6" ]; then IPV6_ENABLED=1; else IPV6_ENABLED=0; fi
fi
if ! ka_bool "$IPV6_ENABLED"; then
	[ -n "$VIP6" ] && ka_log warn "ipv6 is disabled, ignoring vip6=$VIP6"
	VIP6=""
fi
VRID=$(ka_cfg general vrid 51)
ADVERT=$(ka_cfg general advert_int 1)
VERSION=$(ka_cfg general vrrp_version 3)

if [ "$ROLE" = "main" ]; then
	DEF_PRIO=$(ka_cfg main priority 50)
	DEF_PEER=$(ka_cfg main peer_ip "")
	OPP_PRIO=$(ka_cfg peer priority 100)
else
	DEF_PRIO=$(ka_cfg peer priority 150)
	DEF_PEER=$(ka_cfg peer main_ip "")
	OPP_PRIO=$(ka_cfg main priority 50)
fi
PEER_IP=$(ka_cfg general peer_ip "$DEF_PEER")
PEER_IP6=$(ka_cfg general peer_ip6 "")
PRIO=$(ka_cfg general priority "$DEF_PRIO")

PREEMPT=$(ka_cfg general preempt 1)
PREEMPT_DELAY=$(ka_cfg general preempt_delay 30)
UNICAST=$(ka_cfg general unicast 0)
UNICAST_SRC=$(ka_cfg general unicast_src "")

AUTH_TYPE=$(ka_cfg general auth_type none)
AUTH_PASS=$(ka_cfg general auth_pass "")
WEIGHT=$(ka_cfg general health_weight "-110")
CHECK_INTERVAL=$(ka_cfg general check_interval "$(ka_cfg main check_interval 3)")
FALL=$(ka_cfg general fail_threshold "$(ka_cfg main fail_threshold 3)")
RISE=$(ka_cfg general recover_threshold "$(ka_cfg main recover_threshold 2)")
CHECK_TARGETS=$(ka_cfg general check_targets "ping:223.5.5.5,ping:119.29.29.29")
# Internal escape hatch: the init script retries without health tracking when
# keepalived rejects the script (e.g. a firmware whose / is not root-owned).
if ka_bool "${KA_NO_HEALTH:-0}"; then
	CHECK_TARGETS=""
fi
CHECK_MODE=$(ka_cfg general check_mode any)

# ------------------------------------------------------------- validation ---
if [ -z "$VIP" ] && [ -z "$VIP6" ]; then
	err "a VIP (vip or vip6) is required"
fi
[ -n "$VIP" ] && { ka_valid_vip "$VIP" || err "invalid VIP '$VIP'"; }
need_int "vip_prefix" "$VIP_PREFIX" 1 32
need_int "vip6_prefix" "$VIP6_PREFIX" 1 128
need_int "vrid" "$VRID" 1 255
need_int "advert_int" "$ADVERT" 1 10
need_int "vrrp_version" "$VERSION" 2 3
need_int "priority" "$PRIO" 1 254
need_int "preempt_delay" "$PREEMPT_DELAY" 0 3600
need_int "check_interval" "$CHECK_INTERVAL" 2 60
need_int "fail_threshold" "$FALL" 1 20
need_int "recover_threshold" "$RISE" 1 20

if [ -n "$VIP6" ]; then
	ka_valid_ipv6 "$VIP6" || err "invalid IPv6 VIP '$VIP6'"
	[ "$VERSION" = "3" ] || err "an IPv6 VIP requires vrrp_version 3"
fi

case "$CHECK_MODE" in all|any) ;; *) err "check_mode must be all or any (got '$CHECK_MODE')" ;; esac

printf '%s\n' "$WEIGHT" | grep -Eq '^-?[0-9]+$' || err "health_weight must be an integer (got '$WEIGHT')"
if printf '%s\n' "$WEIGHT" | grep -Eq '^-?[0-9]+$'; then
	if [ "$WEIGHT" -lt -250 ] || [ "$WEIGHT" -gt 0 ]; then
		err "health_weight must be between -250 and 0"
	fi
fi

if [ "$VERSION" = "3" ]; then
	case "$AUTH_TYPE" in
		''|none) ;;
		*) err "VRRPv3 has no authentication; set auth_type none or vrrp_version 2" ;;
	esac
else
	case "$AUTH_TYPE" in
		''|none) ;;
		PASS|AH)
			[ -n "$AUTH_PASS" ] || err "auth_pass is required when auth_type is $AUTH_TYPE"
			[ "$(printf '%s' "$AUTH_PASS" | wc -c)" -le 8 ] || err "auth_pass must be 8 characters or fewer"
			case "$AUTH_PASS" in
				*[!A-Za-z0-9]*) err "auth_pass may only contain letters and digits" ;;
			esac
			;;
		*) err "auth_type must be none, PASS or AH (got '$AUTH_TYPE')" ;;
	esac
fi

if ka_bool "$UNICAST"; then
	if [ -n "$VIP" ]; then
		ka_valid_ipv4 "$PEER_IP" || err "unicast requires a valid IPv4 peer_ip (got '$PEER_IP')"
		[ "$PEER_IP" = "$VIP" ] && err "peer_ip must differ from the VIP"
	else
		ka_valid_ipv6 "$PEER_IP6" || err "an IPv6-only unicast setup requires a valid peer_ip6"
	fi
	[ -n "$UNICAST_SRC" ] && { ka_valid_ipv4 "$UNICAST_SRC" || err "invalid unicast_src '$UNICAST_SRC'"; }
	[ -n "$PEER_IP6" ] && { ka_valid_ipv6 "$PEER_IP6" || err "invalid peer_ip6 '$PEER_IP6'"; }
fi

# Local sanity: interface exists, VIP is not an address of the interface.
if command -v ip >/dev/null 2>&1; then
	if ! ip link show dev "$IFACE" >/dev/null 2>&1; then
		iface_err "interface '$IFACE' does not exist"
	else
		for a in $(ka_iface_static_ips "$IFACE" 4); do
			[ "$a" = "$VIP" ] && err "VIP $VIP is a static address of $IFACE; the VIP must be a third address"
		done
		if [ -n "$VIP6" ]; then
			for a in $(ka_iface_static_ips "$IFACE" 6); do
				[ "$a" = "$VIP6" ] && err "IPv6 VIP $VIP6 is a static address of $IFACE"
			done
		fi

		# Catch the most common setup mistake: a VIP that belongs to another
		# subnet than the interface carrying it (clients could never use it).
		_static4=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | grep -v 'proto keepalived' | awk '{print $4}' | head -n 1)
		if [ -n "$_static4" ] && [ -n "$VIP" ]; then
			_spfx=$(printf '%s' "$_static4" | cut -d/ -f2)
			case "$_spfx" in
				8|16|24)
					_sip=$(printf '%s' "$_static4" | cut -d/ -f1)
					_n=$((_spfx / 8))
					_a=$(printf '%s' "$_sip" | awk -v n="$_n" -F. '{ printf "%s", $1; for (i = 2; i <= n; i++) printf ".%s", $i }')
					_b=$(printf '%s' "$VIP" | awk -v n="$_n" -F. '{ printf "%s", $1; for (i = 2; i <= n; i++) printf ".%s", $i }')
					[ "$_a" != "$_b" ] && warn "VIP $VIP is outside the $IFACE subnet ($_static4); LAN clients cannot reach it"
					;;
			esac
		fi
	fi
fi

# Health weight must be able to demote this node below the peer.
if [ -n "$CHECK_TARGETS" ] && [ "$ERRORS" -eq 0 ]; then
	printf '%s\n' "$WEIGHT" | grep -q '^-' || warn "health_weight should be negative so failed checks demote this node"
	DEMOTED=$((PRIO + WEIGHT))
	if [ "$DEMOTED" -ge "$OPP_PRIO" ]; then
		warn "priority $PRIO with weight $WEIGHT yields $DEMOTED, still >= other node priority $OPP_PRIO: health failures cannot trigger a failover"
	fi
fi

if [ "$ERRORS" -gt 0 ]; then
	ka_log err "configuration rejected ($ERRORS error(s))"
	# Exit code 3 tells the init script that only interfaces are missing, so
	# it can retry for a while instead of failing the service at boot.
	if [ "$IFACE_ERRORS" -eq "$ERRORS" ]; then
		exit 3
	fi
	exit 1
fi

# ---------------------------------------------------------------- helpers ---
TMP=$(mktemp 2>/dev/null || printf '/tmp/ka-genconf.%s' "$$")
TMP_IDX=$(mktemp 2>/dev/null || printf '/tmp/ka-genconf-idx.%s' "$$")
trap 'rm -f "$TMP" "$TMP_IDX"' EXIT HUP INT TERM

emit_instance() {
	_inst="$1"; _if="$2"; _vrid="$3"; _prio="$4"; _vip="$5"; _vip6="$6"; _peer="$7"; _prefix="$8"; _peer6="$9"

	printf '\nvrrp_instance %s {\n' "$_inst"
	printf '\tstate BACKUP\n'
	printf '\tinterface %s\n' "$_if"
	printf '\tvirtual_router_id %s\n' "$_vrid"
	printf '\tpriority %s\n' "$_prio"
	printf '\tadvert_int %s\n' "$ADVERT"
	printf '\tversion %s\n' "$VERSION"
	[ -n "$_vip6" ] && printf '\tnative_ipv6\n'

	if [ "$VERSION" = "2" ] && [ "$AUTH_TYPE" != "none" ] && [ -n "$AUTH_TYPE" ]; then
		printf '\tauthentication {\n\t\tauth_type %s\n\t\tauth_pass %s\n\t}\n' "$AUTH_TYPE" "$AUTH_PASS"
	fi

	if ka_bool "$PREEMPT"; then
		[ "$PREEMPT_DELAY" -gt 0 ] && printf '\tpreempt_delay %s\n' "$PREEMPT_DELAY"
	else
		printf '\tnopreempt\n'
	fi

	if ka_bool "$UNICAST"; then
		if [ -n "$_vip6" ]; then
			# an IPv6 instance can only carry an IPv6 unicast peer
			ka_valid_ipv6 "$_peer6" && printf '\tunicast_peer {\n\t\t%s\n\t}\n' "$_peer6"
		elif [ -n "$_peer" ]; then
			[ -n "$UNICAST_SRC" ] && printf '\tunicast_src_ip %s\n' "$UNICAST_SRC"
			ka_valid_ipv4 "$_peer" && printf '\tunicast_peer {\n\t\t%s\n\t}\n' "$_peer"
		fi
	fi

	if [ -n "$_vip6" ]; then
		printf '\tvirtual_ipaddress {\n\t\t%s/%s dev %s\n\t}\n' "$_vip6" "$VIP6_PREFIX" "$_if"
	elif [ -n "$_vip" ]; then
		printf '\tvirtual_ipaddress {\n\t\t%s/%s dev %s\n\t}\n' "$_vip" "$_prefix" "$_if"
	fi

	[ -n "$CHECK_TARGETS" ] && printf '\ttrack_script {\n\t\tchk_ha\n\t}\n'

	# sidecar consumed by status.sh, setup.sh and watchdog.sh:
	# name|interface|vip|vrid|priority|prefix
	_sidecar_vip="$_vip"
	[ -n "$_sidecar_vip" ] || _sidecar_vip="$_vip6"
	printf '%s|%s|%s|%s|%s|%s\n' "$_inst" "$_if" "$_sidecar_vip" "$_vrid" "$_prio" "$_prefix" >> "$TMP_IDX"

	printf '\tnotify_master "%s/notify-master.sh"\n' "$KA_SCRIPTS"
	printf '\tnotify_backup "%s/notify-backup.sh"\n' "$KA_SCRIPTS"
	printf '\tnotify_fault "%s/notify-fault.sh"\n' "$KA_SCRIPTS"
	printf '}\n'
}

# ------------------------------------------------------------------- body ---
{
	printf '# luci-app-keepalived-ha %s -- generated from /etc/config/keepalived-ha, do not edit\n' "$KA_VERSION"
	printf '\nglobal_defs {\n\tenable_script_security\n\tscript_user root\n}\n'

	if [ -n "$CHECK_TARGETS" ]; then
		CHECK_TIMEOUT=$(ka_cfg general check_timeout 2)
		case "$CHECK_TIMEOUT" in ''|*[!0-9]*) CHECK_TIMEOUT=2 ;; esac
		[ "$CHECK_TIMEOUT" -ge 1 ] && [ "$CHECK_TIMEOUT" -le 10 ] || CHECK_TIMEOUT=2
		# keepalived must wait longer than the script's own per-probe timeout,
		# otherwise a single lost packet is reported as a script timeout.
		_TIMEOUT=$((CHECK_TIMEOUT + 1))
		[ "$_TIMEOUT" -gt "$CHECK_INTERVAL" ] && _TIMEOUT=$CHECK_INTERVAL
		[ "$_TIMEOUT" -ge 1 ] || _TIMEOUT=1
		printf '\nvrrp_script chk_ha {\n'
		printf '\tscript "%s/check.sh"\n' "$KA_SCRIPTS"
		printf '\tinterval %s\n' "$CHECK_INTERVAL"
		printf '\tfall %s\n' "$FALL"
		printf '\trise %s\n' "$RISE"
		printf '\ttimeout %s\n' "$_TIMEOUT"
		printf '\tweight %s\n' "$WEIGHT"
		printf '}\n'
	fi

	INST_NAME=$(ka_cfg general instance_name VI_LAN)
	ka_valid_name "$INST_NAME" || err "invalid instance_name '$INST_NAME' (use letters, digits, dot, dash or underscore)"
	[ -n "$INST_NAME" ] || INST_NAME=VI_LAN
	[ -n "$VIP" ] && emit_instance "$INST_NAME" "$IFACE" "$VRID" "$PRIO" "$VIP" "" "$PEER_IP" "$VIP_PREFIX" ""
	[ -n "$VIP6" ] && emit_instance "$(printf '%s_v6' "$INST_NAME")" "$IFACE" "$VRID" "$PRIO" "" "$VIP6" "" "$VIP_PREFIX" "$PEER_IP6"

	# additional instances for multi VLAN setups: config instance 'vlan20'
	for sec in $(uci -q show "$KA_PKG" 2>/dev/null | sed -n 's/^keepalived-ha\.\([^.=]*\)=instance$/\1/p'); do
		ka_bool "$(ka_cfg "$sec" enabled 1)" || continue
		_i_if=$(ka_cfg "$sec" interface "")
		_i_vip=$(ka_cfg "$sec" vip "")
		_i_vip6=$(ka_cfg "$sec" vip6 "")
		_i_vrid=$(ka_cfg "$sec" vrid "")
		_i_prio=$(ka_cfg "$sec" priority "$PRIO")
		_i_peer=$(ka_cfg "$sec" peer_ip "$PEER_IP")
		_i_peer6=$(ka_cfg "$sec" peer_ip6 "$PEER_IP6")
		_i_prefix=$(ka_cfg "$sec" vip_prefix "$VIP_PREFIX")
		need_int "instance '$sec' vip_prefix" "$_i_prefix" 1 32 || continue

		if [ -z "$_i_if" ]; then err "instance '$sec': interface is required"; continue; fi
		if [ -z "$_i_vip" ] && [ -z "$_i_vip6" ]; then err "instance '$sec': vip or vip6 is required"; continue; fi
		need_int "instance '$sec' vrid" "$_i_vrid" 1 255 || continue
		need_int "instance '$sec' priority" "$_i_prio" 1 254 || continue
		[ -n "$_i_vip" ] && { ka_valid_vip "$_i_vip" || { err "instance '$sec': invalid vip '$_i_vip'"; continue; }; }
		[ -z "$_i_vip" ] && [ -z "$_i_vip6" ] && { err "instance '$sec': vip or vip6 is required"; continue; }
		[ -n "$_i_vip6" ] && { ka_valid_ipv6 "$_i_vip6" || { err "instance '$sec': invalid vip6 '$_i_vip6'"; continue; }; }

		[ -n "$_i_vip" ] && emit_instance "$sec" "$_i_if" "$_i_vrid" "$_i_prio" "$_i_vip" "" "$_i_peer" "$_i_prefix" ""
		[ -n "$_i_vip6" ] && emit_instance "$(printf '%s_v6' "$sec")" "$_i_if" "$_i_vrid" "$_i_prio" "" "$_i_vip6" "" "$_i_prefix" "$_i_peer6"
	done
} > "$TMP"

# Duplicate VRIDs are only fatal inside the same address family: the IPv6
# instance legitimately reuses the VRID of its IPv4 sibling.
DUP=$(awk '
	/^vrrp_instance/ {
		if (inst != "") print iface " " vrid " " (v6 ? 6 : 4)
		inst = $2; iface = ""; vrid = ""; v6 = 0; next
	}
	/^[ \t]*interface/ { iface = $2 }
	/^[ \t]*virtual_router_id/ { vrid = $2 }
	/^[ \t]*native_ipv6/ { v6 = 1 }
	END { if (inst != "") print iface " " vrid " " (v6 ? 6 : 4) }
' "$TMP" | sort | uniq -d)
if [ -n "$DUP" ]; then
	ka_log err "duplicate virtual_router_id across instances: $DUP"
	exit 1
fi

case "$MODE" in
	stdout) cat "$TMP" ;;
	check)  ka_log info "configuration is valid" ;;
	*)      ka_write_atomic "$KA_GEN_CONF" < "$TMP" || ka_die "cannot write $KA_GEN_CONF"
	        chmod 0600 "$KA_GEN_CONF" 2>/dev/null
	        ka_write_atomic "$KA_STATE_DIR/instances" < "$TMP_IDX" 2>/dev/null
	        ka_log notice "wrote $KA_GEN_CONF" ;;
esac
exit 0
