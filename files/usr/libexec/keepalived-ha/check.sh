#!/bin/sh
# SPDX-License-Identifier: MIT
# Health probe used by keepalived vrrp_script.
# Exit 0 = healthy, 1 = unhealthy. Writes a small status file for the UI.
#
# Target syntax (comma separated):
#   ping:HOST[:COUNT]        ping:[fd00::1]:COUNT   IPv6 needs brackets
#   tcp:HOST:PORT            tcp:[fd00::1]:53
#   http:URL
#   cmd:SHELL COMMAND

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

# CLI mode used by the LuCI save handler: check.sh --targets LIST [--mode any|all]
CLI=0
CLI_TARGETS=""
CLI_MODE=""
while [ $# -gt 0 ]; do
	case "$1" in
		--targets) CLI_TARGETS="$2"; CLI=1; shift 2 ;;
		--mode) CLI_MODE="$2"; shift 2 ;;
		*) shift ;;
	esac
done

if [ -n "$CLI_TARGETS" ]; then
	TARGETS="$CLI_TARGETS"
else
	TARGETS=$(ka_cfg general check_targets "ping:223.5.5.5,ping:119.29.29.29")
fi
if [ -n "$CLI_MODE" ]; then
	MODE="$CLI_MODE"
else
	MODE=$(ka_cfg general check_mode any)
fi
TIMEOUT=$(ka_cfg general check_timeout 2)
case "$TIMEOUT" in ''|*[!0-9]*) TIMEOUT=2 ;; esac
[ "$TIMEOUT" -ge 1 ] && [ "$TIMEOUT" -le 10 ] || TIMEOUT=2

[ -n "$TARGETS" ] || exit 0

# keepalived kills the script after the vrrp_script timeout; make sure a single
# probe can never outlive that budget (genconf emits check_timeout + 1).
INTERVAL=$(ka_cfg general check_interval 3)
case "$INTERVAL" in ''|*[!0-9]*) INTERVAL=3 ;; esac
[ "$INTERVAL" -ge 2 ] || INTERVAL=2
BUDGET=$((INTERVAL - 1))
P_TIMEOUT=$TIMEOUT
[ "$P_TIMEOUT" -gt "$BUDGET" ] && P_TIMEOUT=$BUDGET

count_colons() {
	printf '%s' "$1" | tr -cd ':' | wc -c | tr -d ' '
}

probe_ping() {
	_target="$1"
	case "$_target" in
		\[*\]:[0-9]*)
			_h=$(printf '%s' "$_target" | sed 's/^\[//; s/\]:[0-9][0-9]*$//')
			_c=$(printf '%s' "$_target" | sed -n 's/^\[.*\]:\([0-9][0-9]*\)$/\1/p')
			;;
		*)
			if [ "$(count_colons "$_target")" -gt 1 ]; then
				_h="$_target"
				_c=1
			else
				_h=$(printf '%s' "$_target" | sed 's/:[0-9][0-9]*$//')
				_c=$(printf '%s' "$_target" | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p')
			fi
			;;
	esac
	[ -n "$_c" ] || _c=1
	case "$_h" in ''|-*|*[!A-Za-z0-9_.:-]*) return 1 ;; esac
	ping -c "$_c" -W "$P_TIMEOUT" -n -q "$_h" >/dev/null 2>&1
}

probe_tcp() {
	_target="$1"
	case "$_target" in
		\[*\]:*)
			_h=$(printf '%s' "$_target" | sed 's/^\[//; s/\]:.*$//')
			_p=$(printf '%s' "$_target" | sed 's/^.*\]:/ /' | tr -d ' ')
			;;
		*)
			if [ "$(count_colons "$_target")" -gt 1 ]; then
				_h=$(printf '%s' "$_target" | sed 's/:[0-9][0-9]*$//')
				_p=$(printf '%s' "$_target" | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p')
			else
				_h=$(printf '%s' "$_target" | cut -d: -f1)
				_p=$(printf '%s' "$_target" | cut -d: -f2)
			fi
			;;
	esac
	case "$_p" in ''|*[!0-9]*) return 1 ;; esac
	case "$_h" in ''|-*|*[!A-Za-z0-9_.:-]*) return 1 ;; esac
	command -v nc >/dev/null 2>&1 || return 1
	if [ "$(count_colons "$_h")" -gt 0 ]; then
		nc -6 -w "$P_TIMEOUT" "$_h" "$_p" </dev/null >/dev/null 2>&1 && return 0
	fi
	nc -w "$P_TIMEOUT" "$_h" "$_p" </dev/null >/dev/null 2>&1
}

probe_http() {
	case "$1" in
		http://*|https://*) ;;
		*) return 1 ;;
	esac
	if command -v curl >/dev/null 2>&1; then
		curl -fsS -m "$P_TIMEOUT" -o /dev/null "$1" >/dev/null 2>&1
		return $?
	fi
	if command -v uclient-fetch >/dev/null 2>&1; then
		uclient-fetch -q -T "$P_TIMEOUT" -O /dev/null "$1" >/dev/null 2>&1
		return $?
	fi
	return 1
}

probe_cmd() {
	if command -v timeout >/dev/null 2>&1; then
		timeout "$P_TIMEOUT" sh -c "$1" >/dev/null 2>&1
		return $?
	fi
	sh -c "$1" >/dev/null 2>&1
}

PASSED=0
FAILED=0
DETAIL=""

_OLDIFS=$IFS
IFS=','
# shellcheck disable=SC2086  # deliberate split on commas, not on spaces
set -- $TARGETS
IFS=$_OLDIFS

TMPD=$(mktemp -d 2>/dev/null) || { TMPD="/tmp/ka-check.$$"; mkdir -p "$TMPD"; }
trap 'rm -rf "$TMPD"' EXIT INT TERM

# Probe every target in parallel: the total runtime is the slowest probe
# instead of the sum, so a single lost packet cannot make keepalived kill the
# script. Each probe is already bounded by P_TIMEOUT.
_i=0
for t in "$@"; do
	t=$(printf '%s' "$t" | sed 's/^ *//; s/ *$//')
	[ -n "$t" ] || continue
	_i=$((_i + 1))
	(
		kind=${t%%:*}
		rest=${t#*:}
		case "$kind" in
			ping) probe_ping "$rest" ;;
			tcp)  probe_tcp  "$rest" ;;
			http) probe_http "$rest" ;;
			cmd)  probe_cmd  "$rest" ;;
			*)    false ;;
		esac
		echo $? > "$TMPD/$_i.rc"
	) &
done
wait

_j=0
for t in "$@"; do
	t=$(printf '%s' "$t" | sed 's/^ *//; s/ *$//')
	[ -n "$t" ] || continue
	_j=$((_j + 1))
	rc=$(cat "$TMPD/$_j.rc" 2>/dev/null || echo 1)
	if [ "$rc" = "0" ]; then
		PASSED=$((PASSED + 1))
		DETAIL="$DETAIL$t:ok "
	else
		FAILED=$((FAILED + 1))
		DETAIL="$DETAIL$t:fail "
	fi
done

if [ "$MODE" = "any" ]; then
	[ "$PASSED" -gt 0 ] && RC=0 || RC=1
else
	[ "$FAILED" -eq 0 ] && RC=0 || RC=1
fi

# Log only on state changes: a failing target would otherwise write a line
# every check interval and flood both syslog and the local log file.
if [ "$CLI" = "0" ]; then
	PREV_OK=$(sed -n 's/^ok=//p' "$KA_STATE_DIR/checks" 2>/dev/null | head -n 1)
	if [ "$RC" != "$PREV_OK" ]; then
		if [ "$RC" = "0" ]; then
			[ -n "$PREV_OK" ] && ka_log notice "health checks recovered: $DETAIL"
		else
			ka_log notice "health checks failing: $DETAIL"
		fi
	fi
fi

if [ "$CLI" = "1" ]; then
	# do not clobber the live check state with a one-off validation
	printf '%s\n' "$DETAIL"
else
	{
		printf 'ok=%s\n' "$RC"
		printf 'ts=%s\n' "$(ka_now)"
		printf 'detail=%s\n' "$DETAIL"
	} | ka_write_atomic "$KA_STATE_DIR/checks" 2>/dev/null
fi

exit "$RC"
