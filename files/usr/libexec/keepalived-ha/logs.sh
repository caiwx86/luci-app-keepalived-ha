#!/bin/sh
# SPDX-License-Identifier: MIT
# Print the recent keepalived related log lines.
N="$1"
case "$N" in ''|*[!0-9]*) N=300 ;; esac
[ "$N" -le 2000 ] || N=2000
if command -v logread >/dev/null 2>&1; then
	logread 2>/dev/null | grep -i 'keepalived' | tail -n "$N"
else
	printf 'logread is not available on this system\n'
fi
exit 0
