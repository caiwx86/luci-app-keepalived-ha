#!/bin/sh
# SPDX-License-Identifier: MIT
# keepalived notify hook: state tracking, hotplug event, webhook, service control.
# keepalived calls: notify_<state> <TYPE> <NAME> <STATE...>

[ -n "$KA_LIBEXEC" ] || KA_LIBEXEC="/usr/libexec/keepalived-ha"
. "$KA_LIBEXEC/lib.sh"

# The notify-master/backup/fault.sh wrappers pass the state explicitly,
# because some keepalived builds invoke notify scripts without arguments.
STATE=""
case "$1" in
	MASTER|BACKUP|FAULT|STOP) STATE="$1"; shift ;;
esac

TYPE=""
[ $# -ge 1 ] && TYPE="$1"
NAME=""
[ $# -ge 2 ] && NAME="$2"
if [ $# -ge 2 ]; then
	shift 2
else
	shift $#
fi
ARGS="$*"

# Otherwise keepalived may pass several states; the last one wins.
if [ -z "$STATE" ]; then
	for a in $ARGS; do
		case "$a" in
			MASTER|BACKUP|FAULT|STOP) STATE="$a" ;;
		esac
	done
fi
if [ -z "$STATE" ]; then
	case "$TYPE" in
		MASTER|BACKUP|FAULT|STOP) STATE="$TYPE" ;;
	esac
fi
if [ -z "$STATE" ]; then
	ka_log warn "notify called without a state (type '$TYPE' name '$NAME')"
	exit 0
fi
[ -n "$NAME" ] || NAME=$(ka_cfg general instance_name VI_LAN)

HOST=$(cat /proc/sys/kernel/hostname 2>/dev/null || uname -n 2>/dev/null || echo router)
PREV=$(ka_state_get "$NAME")

ka_state_set "$NAME" "$STATE"
ka_log notice "instance $NAME -> $STATE"

# ------------------------------------------------------------------ hotplug -
if ka_bool "$(ka_cfg general notify_hotplug 1)"; then
	if command -v hotplug-call >/dev/null 2>&1; then
		ACTION="$STATE" INSTANCE="$NAME" HOST="$HOST" hotplug-call keepalived-ha >/dev/null 2>&1
	fi
fi

# ------------------------------------------------------------------ webhook -
WEBHOOK=$(ka_cfg general notify_webhook "")
case "$WEBHOOK" in
	''|http://*|https://*) ;;
	*)
		ka_log warn "ignoring notify_webhook '$WEBHOOK' (only http:// and https:// are supported)"
		WEBHOOK=""
		;;
esac
if [ -n "$WEBHOOK" ] && [ "$STATE" != "$PREV" ]; then
	_DATA=$(ka_cfg general notify_webhook_data '{"text":"@HOST@ @INSTANCE@ @STATE@"}')
	_ESC_HOST=$(ka_json_escape "$HOST")
	_ESC_NAME=$(ka_json_escape "$NAME")
	_ESC_STATE=$(ka_json_escape "$STATE")
	_DATA=$(printf '%s' "$_DATA" | sed -e "s|@HOST@|$_ESC_HOST|g" -e "s|@INSTANCE@|$_ESC_NAME|g" -e "s|@STATE@|$_ESC_STATE|g")
	_WT=$(ka_cfg general notify_webhook_timeout 5)
	case "$_WT" in ''|*[!0-9]*) _WT=5 ;; esac
	(
		if command -v curl >/dev/null 2>&1; then
			curl -fsS -m "$_WT" -X POST -H 'Content-Type: application/json' \
				--data-raw "$_DATA" "$WEBHOOK" >/dev/null 2>&1
		elif command -v uclient-fetch >/dev/null 2>&1; then
			uclient-fetch -q -T "$_WT" --post-data="$_DATA" \
				--header='Content-Type: application/json' -O /dev/null "$WEBHOOK" >/dev/null 2>&1
		fi
	) </dev/null >/dev/null 2>&1 &
fi

# ---------------------------------------------------------- service control -
SVC_ENABLED=$(ka_cfg general control_service 1)
# Deduplicate per instance: a VI_LAN_v6 BACKUP must not stop the service that
# VI_LAN started when it became MASTER.
LAST=$(ka_flag_get "last_service_action.$NAME")
if ka_bool "$SVC_ENABLED" && [ "$STATE" != "$PREV" ] && [ "$STATE" != "STOP" ]; then
	case "$STATE" in
		MASTER)
			CMD=$(ka_cfg general control_cmd_master start)
			case "$CMD" in
				start|restart|stop|enable|disable) ;;
				*) CMD="start" ;;
			esac
			;;
		*)
			CMD=$(ka_cfg general control_cmd_backup stop)
			case "$CMD" in
				start|restart|stop|enable|disable) ;;
				*) CMD="stop" ;;
			esac
			;;
	esac

	if [ "$LAST" = "$STATE" ]; then
		ka_log debug "service action for $STATE already done, skipping"
	else
		ka_flag_set "last_service_action.$NAME" "$STATE"
		(
			ka_lock "service" || exit 0
			_custom=$(ka_cfg general "control_custom_$CMD" "")
			_svc=$(ka_cfg general control_service_name "")
			if [ -n "$_custom" ]; then
				sh -c "$_custom" >/dev/null 2>&1
				ka_log notice "custom hook for $STATE executed"
			elif [ -n "$_svc" ] && [ -x "/etc/init.d/$_svc" ]; then
				"/etc/init.d/$_svc" "$CMD" >/dev/null 2>&1
				ka_log notice "service $_svc $CMD ($STATE)"
			fi
		) </dev/null >/dev/null 2>&1 &
	fi
fi

# ------------------------------------------------------- conntrackd (opt-in) -
if ka_bool "$(ka_cfg general conntrack 0)" && [ "$STATE" = "MASTER" ]; then
	if command -v conntrackd >/dev/null 2>&1; then
		conntrackd -c >/dev/null 2>&1
	fi
fi

exit 0
