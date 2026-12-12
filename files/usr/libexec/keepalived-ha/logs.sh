#!/bin/sh
# SPDX-License-Identifier: MIT
# Print the recent keepalived related log lines.
#
# The syslog ring buffer is small and busy routers rotate it within minutes,
# so we also keep our own events in /var/log/keepalived-ha.log. Prefer syslog
# while it has enough lines, otherwise fall back to (or combine with) the file.
N="$1"
case "$N" in ''|*[!0-9]*) N=300 ;; esac
[ "$N" -le 2000 ] || N=2000

LOG_FILE="$KA_LOG_FILE"
[ -n "$LOG_FILE" ] || LOG_FILE="/var/log/keepalived-ha.log"
TMPD=$(mktemp -d 2>/dev/null) || { TMPD="/tmp/ka-logs.$$"; mkdir -p "$TMPD"; }

if command -v logread >/dev/null 2>&1; then
	if ! logread -e keepalived >"$TMPD/sys" 2>/dev/null; then
		logread 2>/dev/null | grep -i 'keepalived' >"$TMPD/sys"
	fi
else
	: >"$TMPD/sys"
fi

if [ -f "$LOG_FILE" ]; then
	tail -n "$N" "$LOG_FILE" >"$TMPD/local" 2>/dev/null
else
	: >"$TMPD/local"
fi

S=$(wc -l <"$TMPD/sys" 2>/dev/null || echo 0)
L=$(wc -l <"$TMPD/local" 2>/dev/null || echo 0)

if [ "$S" -eq 0 ] && [ "$L" -eq 0 ]; then
	echo "最近没有 keepalived 相关日志。"
	echo "syslog 缓冲会滚动；可执行 /etc/init.d/keepalived-ha reload 或等待状态变化后再查看。"
elif [ "$S" -ge 20 ] || [ "$L" -eq 0 ]; then
	tail -n "$N" "$TMPD/sys"
else
	echo "== 本地记录（syslog 缓冲已滚动）=="
	tail -n "$N" "$TMPD/local"
	echo
	echo "== syslog =="
	tail -n "$N" "$TMPD/sys"
fi

rm -rf "$TMPD"
exit 0
