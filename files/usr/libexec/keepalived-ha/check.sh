#!/bin/sh
# SPDX-License-Identifier: MIT
# Health probe used by keepalived vrrp_script.
# Exit 0 = healthy, 1 = unhealthy. Writes a small status file for the UI.

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

TARGETS=$(ka_cfg general check_targets "")
MODE=$(ka_cfg general check_mode all)
TIMEOUT=$(ka_cfg general check_timeout 2)
case "$TIMEOUT" in ''|*[!0-9]*) TIMEOUT=2 ;; esac
[ "$TIMEOUT" -ge 1 ] && [ "$TIMEOUT" -le 10 ] || TIMEOUT=2

# No configured target means "always healthy".
[ -n "$TARGETS" ] || exit 0

probe_ping() {
	_h=$(printf '%s' "$1" | sed 's/:[0-9]*$//')
	_c=$(printf '%s' "$1" | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p')
	[ -n "$_c" ] || _c=1
	ping -c "$_c" -W "$TIMEOUT" -n -q "$_h" >/dev/null 2>&1
}

probe_tcp() {
	_h=$(printf '%s' "$1" | cut -d: -f1)
	_p=$(printf '%s' "$1" | cut -d: -f2)
	case "$_p" in ''|*[!0-9]*) return 1 ;; esac
	command -v nc >/dev/null 2>&1 || return 1
	nc -w "$TIMEOUT" "$_h" "$_p" </dev/null >/dev/null 2>&1
}

probe_http() {
	if command -v curl >/dev/null 2>&1; then
		curl -fsS -m "$TIMEOUT" -o /dev/null "$1" >/dev/null 2>&1
		return $?
	fi
	if command -v uclient-fetch >/dev/null 2>&1; then
		uclient-fetch -q -T "$TIMEOUT" -O /dev/null "$1" >/dev/null 2>&1
		return $?
	fi
	return 1
}

probe_cmd() {
	if command -v timeout >/dev/null 2>&1; then
		timeout "$TIMEOUT" sh -c "$1" >/dev/null 2>&1
		return $?
	fi
	sh -c "$1" >/dev/null 2>&1
}

# keepalived runs this script with a hard timeout; make sure we always return
# before that deadline instead of being killed (a killed script counts as a
# failed check and would demote the node for no reason).
BUDGET=$(ka_cfg general check_interval 3)
case "$BUDGET" in ''|*[!0-9]*) BUDGET=3 ;; esac
[ "$BUDGET" -ge 2 ] && [ "$BUDGET" -le 60 ] || BUDGET=3
BUDGET=$((BUDGET - 1))
START=$(ka_now)

PASSED=0
FAILED=0
DETAIL=""

_OLDIFS=$IFS
IFS=','
set -- $TARGETS
IFS=$_OLDIFS

for t in "$@"; do
	t=$(printf '%s' "$t" | sed 's/^ *//; s/ *$//')
	[ -n "$t" ] || continue
	kind=$(printf '%s' "$t" | cut -d: -f1)
	rest=$(printf '%s' "$t" | cut -d: -f2-)

	ELAPSED=$(( $(ka_now) - START ))
	if [ "$ELAPSED" -ge "$BUDGET" ]; then
		ka_log warn "health check budget exhausted before $t"
		FAILED=$((FAILED + 1))
		DETAIL="$DETAIL$t:timeout "
		continue
	fi

	case "$kind" in
		ping) probe_ping "$rest"; rc=$? ;;
		tcp)  probe_tcp  "$rest"; rc=$? ;;
		http) probe_http "$rest"; rc=$? ;;
		cmd)  probe_cmd  "$rest"; rc=$? ;;
		*)    rc=1 ;;
	esac

	if [ "$rc" = "0" ]; then
		PASSED=$((PASSED + 1))
		DETAIL="$DETAIL$t:ok "
	else
		FAILED=$((FAILED + 1))
		DETAIL="$DETAIL$t:fail "
		ka_log notice "health probe failed: $t"
	fi
done

if [ "$MODE" = "any" ]; then
	[ "$PASSED" -gt 0 ] && RC=0 || RC=1
else
	[ "$FAILED" -eq 0 ] && RC=0 || RC=1
fi

{
	printf 'ok=%s\n' "$RC"
	printf 'ts=%s\n' "$(ka_now)"
	printf 'detail=%s\n' "$DETAIL"
} | ka_write_atomic "$KA_STATE_DIR/checks" 2>/dev/null

exit "$RC"
