#!/bin/sh
# Generated entry point: keepalived may invoke notify scripts without
# arguments, so the state is hardcoded here.
exec /usr/libexec/keepalived-ha/notify.sh MASTER
