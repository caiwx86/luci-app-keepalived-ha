#!/bin/sh
# SPDX-License-Identifier: MIT
# luci-app-keepalived-ha v2 -- shared helpers.
# Target: POSIX sh (busybox ash on OpenWrt, dash on CI).

KA_PKG="keepalived-ha"
KA_VERSION="2.0.0"

[ -n "$KA_STATE_DIR" ] || KA_STATE_DIR="/var/run/keepalived-ha"
[ -n "$KA_GEN_CONF" ] || KA_GEN_CONF="/var/etc/keepalived-ha.conf"
[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
# The syslog ring is small (64 KB by default) and rotates quickly on busy
# routers, so keep a local copy of our own events as well.
[ -n "$KA_LOG_FILE" ] || KA_LOG_FILE="/var/log/keepalived-ha.log"

# ---------------------------------------------------------------- logging ---
ka_log() {
	_ka_lvl="$1"; shift
	case "$_ka_lvl" in
		debug)  _ka_pri="debug" ;;
		notice) _ka_pri="notice" ;;
		warn)   _ka_pri="warning" ;;
		err)    _ka_pri="err" ;;
		*)      _ka_pri="info" ;;
	esac
	if command -v logger >/dev/null 2>&1; then
		logger -t "$KA_PKG" -p "user.$_ka_pri" "$*" 2>/dev/null
	fi
	mkdir -p "$(dirname "$KA_LOG_FILE")" 2>/dev/null
	echo "$(date '+%Y-%m-%d %H:%M:%S') $_ka_lvl $*" >> "$KA_LOG_FILE" 2>/dev/null
	if [ "$(wc -c < "$KA_LOG_FILE" 2>/dev/null || echo 0)" -gt 262144 ]; then
		mv -f "$KA_LOG_FILE" "$KA_LOG_FILE.1" 2>/dev/null
	fi
	case "$_ka_lvl" in
		warn|err) printf '%s\n' "$*" >&2 ;;
	esac
	return 0
}

ka_die() { ka_log err "$*"; exit 1; }

# ------------------------------------------------------------------- uci ----
# ka_cfg <section> <option> [default]
ka_cfg() {
	_ka_def=""
	[ $# -ge 3 ] && _ka_def="$3"
	_ka_v=$(uci -q get "$KA_PKG.$1.$2" 2>/dev/null)
	[ -n "$_ka_v" ] || _ka_v="$_ka_def"
	printf '%s' "$_ka_v"
}

ka_bool() {
	case "$1" in
		1|on|true|yes|enabled|enable) return 0 ;;
	esac
	return 1
}

# ------------------------------------------------------------------ misc ----
ka_ensure_dir() {
	[ -d "$1" ] || mkdir -p "$1" 2>/dev/null
	[ -d "$1" ]
}

# ka_write_atomic <dest> ; stdin is the payload
ka_write_atomic() {
	_ka_dst="$1"
	_ka_dir=$(dirname "$_ka_dst")
	ka_ensure_dir "$_ka_dir" || return 1
	_ka_tmp="$_ka_dst.tmp.$$"
	cat > "$_ka_tmp" || { rm -f "$_ka_tmp"; return 1; }
	chmod 0644 "$_ka_tmp" 2>/dev/null
	mv -f "$_ka_tmp" "$_ka_dst" || { rm -f "$_ka_tmp"; return 1; }
	return 0
}

# ka_lock <name>  -- serialise mutating operations, non blocking
ka_lock() {
	ka_ensure_dir "$KA_STATE_DIR" || return 0
	if ! command -v flock >/dev/null 2>&1; then
		return 0
	fi
	exec 9>"$KA_STATE_DIR/$1.lock" || return 0
	flock -n 9 || return 1
	return 0
}

# ------------------------------------------------------------------ json ----
ka_json_escape() {
	printf '%s' "$1" | tr -d '\000-\037' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# Instance names end up in keepalived config keywords and state file names.
ka_valid_name() {
	case "$1" in
		''|*[!A-Za-z0-9_.-]*) return 1 ;;
	esac
	[ "$(printf '%s' "$1" | wc -c)" -le 32 ]
}

# ------------------------------------------------------------------- net ----
ka_valid_ipv4() {
	case "$1" in
		''|*[!0-9.]*) return 1 ;;
	esac
	printf '%s\n' "$1" | awk -F. 'NF==4 { for (i=1;i<=4;i++) { if ($i !~ /^[0-9]+$/ || $i+0 > 255) exit 1 } exit 0 } { exit 1 }'
}

ka_valid_ipv6() {
	case "$1" in
		*'*'*|*'/'*|*' '*) return 1 ;;
	esac
	case "$1" in
		*:*) ;;
		*) return 1 ;;
	esac
	printf '%s' "$1" | grep -Eq '^[0-9A-Fa-f:.]+$' || return 1
	[ "$(printf '%s' "$1" | wc -c)" -le 45 ] || return 1
	return 0
}

ka_valid_vip() {
	if ka_valid_ipv4 "$1"; then return 0; fi
	if ka_valid_ipv6 "$1"; then return 0; fi
	return 1
}

# ka_iface_ips <iface> <4|6>  -- one address per line, no prefix
ka_iface_ips() {
	ip "-$2" -o addr show dev "$1" 2>/dev/null | awk '{print $4}' | cut -d/ -f1
}

# ka_iface_static_ips <iface> <4|6> -- like ka_iface_ips but skips the
# addresses that keepalived itself owns (they carry "proto keepalived"),
# otherwise a reload would mistake its own VIP for a static address.
ka_iface_static_ips() {
	ip "-$2" -o addr show dev "$1" 2>/dev/null | grep -v 'proto keepalived' | awk '{print $4}' | cut -d/ -f1
}

# ka_vip_bound <vip> <iface> -- exact CIDR match, never substring
ka_vip_bound() {
	case "$1" in
		*:*) _ka_fam=6 ;;
		*)   _ka_fam=4 ;;
	esac
	ip "-$_ka_fam" -o addr show dev "$2" 2>/dev/null | awk -v v="$1" '{ n=split($4,p,"/"); if (p[1]==v) { found=1 } } END { exit found?0:1 }'
}

ka_keepalived_running() {
	# Only count the instance that runs our generated configuration, never an
	# unrelated keepalived (e.g. the official luci-app-keepalived service).
	pgrep -f "keepalived.*$KA_GEN_CONF" >/dev/null 2>&1
}

ka_now() { date +%s; }

# ------------------------------------------------------------------ state ---
ka_state_set() {
	ka_ensure_dir "$KA_STATE_DIR" || return 1
	_ka_st_name="$1"; _ka_st_val="$2"
	{
		printf 'state=%s\n' "$_ka_st_val"
		printf 'ts=%s\n' "$(ka_now)"
		printf 'pid=%s\n' "$$"
	} | ka_write_atomic "$KA_STATE_DIR/$_ka_st_name.state"
}

ka_state_get() {
	sed -n 's/^state=//p' "$KA_STATE_DIR/$1.state" 2>/dev/null | head -n 1
}

# ka_state_since <inst> -- seconds the current state has been held (0 if unknown)
ka_state_since() {
	_ka_ts=$(sed -n 's/^ts=//p' "$KA_STATE_DIR/$1.state" 2>/dev/null | head -n 1)
	case "$_ka_ts" in
		''|*[!0-9]*) printf '0'; return 0 ;;
	esac
	_ka_now=$(ka_now)
	[ "$_ka_now" -ge "$_ka_ts" ] || { printf '0'; return 0; }
	printf '%s' $((_ka_now - _ka_ts))
}

# ka_flag_set <name> <value>  -- small key/value scratch file in state dir
ka_flag_set() {
	ka_ensure_dir "$KA_STATE_DIR" || return 1
	printf '%s %s\n' "$(ka_now)" "$2" | ka_write_atomic "$KA_STATE_DIR/$1"
}

ka_flag_get() {
	awk '{print $2}' "$KA_STATE_DIR/$1" 2>/dev/null | head -n 1
}
