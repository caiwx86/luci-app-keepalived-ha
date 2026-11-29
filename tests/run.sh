#!/bin/sh
# luci-app-keepalived-ha test runner.
# Usage: tests/run.sh [pattern]
# Exits non-zero if any test fails.

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="$ROOT/files/usr/libexec/keepalived-ha"
STUBS="$ROOT/tests/stubs"
PATTERN="$1"

TOTAL=0
PASS=0
FAIL=0
FAILED_NAMES=""

ok() {
	TOTAL=$((TOTAL + 1)); PASS=$((PASS + 1))
	printf 'ok %d - %s\n' "$TOTAL" "$1"
}

no() {
	TOTAL=$((TOTAL + 1)); FAIL=$((FAIL + 1))
	FAILED_NAMES="$FAILED_NAMES
  - $1"
	printf 'not ok %d - %s\n' "$TOTAL" "$1"
	[ -n "$2" ] && printf '#   %s\n' "$2"
}

# ---------------------------------------------------------------- helpers ---
fixture() {
	FIX=$(mktemp -d 2>/dev/null) || { echo "cannot create temp dir"; exit 2; }
	mkdir -p "$FIX/state"
	export UCI_CONFIG="$FIX/uci"
	export KA_LIBEXEC="$BIN"
	export KA_STATE_DIR="$FIX/state"
	export KA_GEN_CONF="$FIX/keepalived.conf"
	export KA_SCRIPTS="/usr/libexec/keepalived-ha"
	export LOGGER_LOG="$FIX/logger.log"
	export HOTPLUG_LOG="$FIX/hotplug.log"
	export NFT_LOG="$FIX/nft.log"
	export CURL_LOG="$FIX/curl.log"
	export PING_LOG="$FIX/ping.log"
	export UCI_SET_LOG="$FIX/set.log"
	export IP_ADDRS="br-lan 4 192.168.1.1/24;br-lan 6 fd00::1/64;eth1 4 10.0.0.2/24"
	export IP_LINKS="br-lan eth1"
	export PATH="$STUBS:$PATH"
	: > "$LOGGER_LOG"
}

cleanup() {
	[ -n "$FIX" ] && rm -rf "$FIX"
	FIX=""
}

# genconf with the current fixture; stdout captured in $OUT, status in $RC
gen() {
	OUT=$(dash "$BIN/genconf.sh" "$@" 2>"$FIX/gen.err")
	RC=$?
	ERR=$(cat "$FIX/gen.err")
}

has() {
	printf '%s' "$OUT" | grep -q -- "$1"
}

base_main() {
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option role 'main'
	option vip '192.168.1.5'
	option vip_prefix '24'
	option interface 'br-lan'
	option vrid '51'
	option peer_ip '192.168.1.3'
EOF
}

# ------------------------------------------------------------------ cases ---
t_main_defaults() {
	fixture; base_main; gen --stdout
	[ "$RC" = "0" ] || { no "genconf: main role exits 0" "$ERR"; return; }
	has 'priority 50' && has 'state BACKUP' && has '192.168.1.5/24 dev br-lan' \
		&& has 'version 3' && ! has 'authentication' \
		&& ok "genconf: main role defaults (prio 50, v3, VIP /24)" \
		|| no "genconf: main role defaults" "$OUT"
	cleanup
}

t_peer_defaults() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option role 'peer'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '51'
EOF
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option role 'peer'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '51'
EOF
	cat >> "$UCI_CONFIG" <<'EOF'
config peer 'peer'
	option main_ip '192.168.1.2'
	option priority '100'
EOF
	gen --stdout
	[ "$RC" = "0" ] || { no "genconf: peer role exits 0" "$ERR"; return; }
	has 'priority 100' && ok "genconf: peer role defaults (prio 100)" || no "genconf: peer role defaults" "$OUT"
	cleanup
}

t_unicast() {
	fixture; base_main
	{ base_main_cfg=$(cat "$UCI_CONFIG"); printf '%s\n\toption unicast '"'"'1'"'"'\n\toption peer_ip '"'"'192.168.1.3'"'"'\n' "$base_main_cfg"; } > "$FIX/u2"
	mv "$FIX/u2" "$UCI_CONFIG"
	gen --stdout
	[ "$RC" = "0" ] || { no "genconf: unicast exits 0" "$ERR"; return; }
	has 'unicast_peer {' && has '192.168.1.3' && ok "genconf: unicast peer block emitted" || no "genconf: unicast peer block" "$OUT"
	cleanup
}

t_auth_v2() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '51'
	option vrrp_version '2'
	option auth_type 'PASS'
	option auth_pass 'abc12345'
EOF
	gen --stdout
	[ "$RC" = "0" ] || { no "genconf: v2 auth exits 0" "$ERR"; return; }
	has 'auth_type PASS' && has 'auth_pass abc12345' && ok "genconf: v2 PASS authentication emitted" || no "genconf: v2 auth" "$OUT"
	cleanup
}

t_auth_v3_rejected() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '51'
	option vrrp_version '3'
	option auth_type 'PASS'
	option auth_pass 'abc12345'
EOF
	gen --check
	[ "$RC" != "0" ] && ok "genconf: v3 + authentication rejected" || no "genconf: v3 + authentication rejected" "exit=$RC"
	cleanup
}

t_vrid_out_of_range() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '300'
EOF
	gen --check
	[ "$RC" != "0" ] && ok "genconf: vrid 300 rejected" || no "genconf: vrid 300 rejected" "exit=$RC"
	cleanup
}

t_vip_is_local_addr() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option vip '192.168.1.1'
	option interface 'br-lan'
	option vrid '51'
EOF
	gen --check
	[ "$RC" != "0" ] && ok "genconf: VIP equal to interface address rejected" || no "genconf: VIP equal to interface address rejected" "exit=$RC"
	cleanup
}

t_ipv6() {
	fixture; base_main
	printf '\toption vip6 '"'"'fd00::5'"'"'\n' >> "$UCI_CONFIG"
	gen --stdout
	[ "$RC" = "0" ] || { no "genconf: ipv6 exits 0" "$ERR"; return; }
	has 'VI_LAN_v6' && has 'native_ipv6' && has 'fd00::5/64 dev br-lan' \
		&& ok "genconf: IPv6 VIP gets its own native_ipv6 instance" || no "genconf: ipv6 instance" "$OUT"
	cleanup
}

t_multi_instance() {
	fixture; base_main
	cat >> "$UCI_CONFIG" <<'EOF'
config instance 'vlan20'
	option interface 'eth1'
	option vip '10.0.0.5'
	option vrid '120'
	option priority '100'
EOF
	gen --stdout
	[ "$RC" = "0" ] || { no "genconf: multi instance exits 0" "$ERR"; return; }
	has 'vrrp_instance vlan20' && has '10.0.0.5/24 dev eth1' \
		&& ok "genconf: extra instance rendered" || no "genconf: extra instance" "$OUT"
	cleanup
}

t_duplicate_vrid() {
	fixture; base_main
	cat >> "$UCI_CONFIG" <<'EOF'
config instance 'vlan20'
	option interface 'br-lan'
	option vip '10.0.0.5'
	option vrid '51'
EOF
	gen --check
	[ "$RC" != "0" ] && ok "genconf: duplicate VRID on the same interface rejected" || no "genconf: duplicate VRID rejected" "exit=$RC"
	cleanup
}

t_weak_weight_warns() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option role 'peer'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '51'
	option priority '100'
	option peer_ip '192.168.1.2'
	option check_targets 'ping:223.5.5.5'
	option health_weight '-10'
EOF
	cat >> "$UCI_CONFIG" <<'EOF'
config main 'main'
	option priority '50'
EOF
	gen --check
	[ "$RC" = "0" ] || { no "genconf: weak weight still valid" "$ERR"; return; }
	grep -q 'cannot trigger a failover\|failover will not happen' "$LOGGER_LOG" \
		&& ok "genconf: weak health weight produces a warning" || no "genconf: weak weight warning" "$(cat "$LOGGER_LOG")"
	cleanup
}

t_no_checks_no_script() {
	fixture; base_main; gen --stdout
	! has 'vrrp_script' && ! has 'track_script' \
		&& ok "genconf: no checks -> no vrrp_script/track_script" || no "genconf: no checks -> no script" "$OUT"
	cleanup
}

t_preempt_modes() {
	fixture; base_main
	printf '\toption preempt '"'"'0'"'"'\n' >> "$UCI_CONFIG"
	gen --stdout
	has 'nopreempt' && ok "genconf: preempt=0 emits nopreempt" || no "genconf: nopreempt" "$OUT"

	fixture; base_main
	printf '\toption preempt '"'"'1'"'"'\n\toption preempt_delay '"'"'30'"'"'\n' >> "$UCI_CONFIG"
	gen --stdout
	has 'preempt_delay 30' && ok "genconf: preempt_delay emitted" || no "genconf: preempt_delay" "$OUT"
	cleanup
}

t_idempotent() {
	fixture; base_main
	gen --stdout; first="$OUT"
	gen --stdout
	[ "$first" = "$OUT" ] && ok "genconf: output is deterministic" || no "genconf: output is deterministic" "differs"
	gen
	a=$(cat "$KA_GEN_CONF")
	gen
	b=$(cat "$KA_GEN_CONF")
	[ "$a" = "$b" ] && [ -s "$KA_GEN_CONF" ] && ok "genconf: write mode is idempotent" || no "genconf: write mode idempotent" ""
	cleanup
}

t_check_does_not_write() {
	fixture; base_main
	gen --check
	[ "$RC" = "0" ] && [ ! -f "$KA_GEN_CONF" ] \
		&& ok "genconf: --check writes nothing" || no "genconf: --check writes nothing" "exit=$RC"
	cleanup
}


# ------------------------------------------------------------ health checks --
t_check_ping_fail() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option check_targets 'ping:192.168.1.3'
	option check_mode 'all'
EOF
	PING_FAIL=1 dash "$BIN/check.sh" >/dev/null 2>&1
	rc=$?
	okv=$(sed -n 's/^ok=//p' "$KA_STATE_DIR/checks" 2>/dev/null)
	[ "$rc" = "1" ] && [ "$okv" = "1" ] && ok "check: failing ping returns 1 and records status" \
		|| no "check: failing ping returns 1" "rc=$rc ok=$okv"
	cleanup
}

t_check_cmd_ok() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option check_targets 'cmd:test -d /tmp'
EOF
	PING_FAIL= dash "$BIN/check.sh" >/dev/null 2>&1
	rc=$?
	okv=$(sed -n 's/^ok=//p' "$KA_STATE_DIR/checks" 2>/dev/null)
	[ "$rc" = "0" ] && [ "$okv" = "0" ] && ok "check: passing cmd returns 0 and records status" \
		|| no "check: passing cmd returns 0" "rc=$rc ok=$okv"
	cleanup
}

t_check_any_mode() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option check_targets 'ping:1.1.1.1, cmd:false'
	option check_mode 'any'
EOF
	PING_FAIL= dash "$BIN/check.sh" >/dev/null 2>&1
	[ "$?" = "0" ] && ok "check: any mode passes when one target succeeds" \
		|| no "check: any mode" "expected 0"
	cleanup
}

# ----------------------------------------------------------------- notify ----
t_notify_state_and_hotplug() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option instance_name 'VI_LAN'
	option notify_hotplug '1'
	option control_service '0'
EOF
	dash "$BIN/notify.sh" INSTANCE VI_LAN MASTER >/dev/null 2>&1
	st=$(sed -n 's/^state=//p' "$KA_STATE_DIR/VI_LAN.state" 2>/dev/null)
	[ "$st" = "MASTER" ] && ok "notify: MASTER state persisted" || no "notify: state persisted" "got '$st'"
	grep -q '^MASTER VI_LAN keepalived-ha$' "$HOTPLUG_LOG" 2>/dev/null \
		&& ok "notify: hotplug event fired with ACTION/INSTANCE" || no "notify: hotplug event" "$(cat "$HOTPLUG_LOG" 2>/dev/null)"
	cleanup
}

t_notify_service_hook_once() {
	fixture
	cat > "$UCI_CONFIG" <<EOF
config general 'general'
	option instance_name 'VI_LAN'
	option notify_hotplug '0'
	option control_service '1'
	option control_custom_start 'echo started >> $FIX/MARKER'
EOF
	dash "$BIN/notify.sh" INSTANCE VI_LAN MASTER >/dev/null 2>&1
	sleep 1
	dash "$BIN/notify.sh" INSTANCE VI_LAN MASTER >/dev/null 2>&1
	sleep 1
	if [ -f "$FIX/MARKER" ]; then
		n=$(wc -l < "$FIX/MARKER" | tr -d ' ')
		[ "$n" = "1" ] && ok "notify: service hook runs once per transition" || no "notify: dedup" "ran $n times"
	else
		no "notify: service hook ran" "marker missing"
	fi
	cleanup
}

t_notify_webhook() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option instance_name 'VI_LAN'
	option notify_hotplug '0'
	option control_service '0'
	option notify_webhook 'https://example.invalid/hook'
	option notify_webhook_data '{"text":"@HOST@ @INSTANCE@ @STATE@"}'
EOF
	CURL_LOG="$FIX/curl.log" dash "$BIN/notify.sh" INSTANCE VI_LAN BACKUP >/dev/null 2>&1
	sleep 1
	grep -q 'example.invalid/hook' "$FIX/curl.log" 2>/dev/null \
		&& ok "notify: webhook invoked asynchronously" || no "notify: webhook invoked" "$(cat "$FIX/curl.log" 2>/dev/null)"
	cleanup
}

# ----------------------------------------------------------------- status ----
t_status_json() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option role 'peer'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option peer_ip '192.168.1.2'
EOF
	printf 'VI_LAN|br-lan|192.168.1.5|51|100|24\n' > "$KA_STATE_DIR/instances"
	printf 'state=MASTER\nts=%s\n' "$(date +%s)" > "$KA_STATE_DIR/VI_LAN.state"
	printf '0 1\n' > "$KA_STATE_DIR/peer_alive"
	IP_ADDRS="br-lan 4 192.168.1.1/24;br-lan 4 192.168.1.5/24" \
		dash "$BIN/status.sh" --json > "$FIX/status.json" 2>/dev/null
	if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$FIX/status.json" 2>/dev/null; then
		ok "status: emits valid JSON"
	else
		no "status: emits valid JSON" "$(cat "$FIX/status.json")"
	fi
	python3 - "$FIX/status.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["config"]["role"] == "peer", d
assert d["instances"][0]["state"] == "MASTER", d
assert d["instances"][0]["bound"] is True, d
assert d["peer"]["alive"] is True, d
EOF
	[ "$?" = "0" ] && ok "status: role/state/bound/peer fields are correct" || no "status: field values" "$(cat "$FIX/status.json")"
	cleanup
}

# ------------------------------------------------------------------ setup ----
t_setup_firewall_and_sysctl() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option interface 'br-lan'
	option anti_rp_filter '1'
EOF
	: > "$FIX/nft.log"
	KA_SYSCTL_FILE="$FIX/sysctl.conf" NFT_LOG="$FIX/nft.log" NFT_STATE=absent \
		dash "$BIN/setup.sh" >/dev/null 2>&1
	grep -q 'ip_nonlocal_bind=1' "$FIX/sysctl.conf" 2>/dev/null \
		&& ok "setup: ip_nonlocal_bind written" || no "setup: sysctl" "$(cat "$FIX/sysctl.conf" 2>/dev/null)"
	grep -q 'add table inet keepalived_ha' "$FIX/nft.log" 2>/dev/null \
		&& ok "setup: dedicated VRRP nft table created" || no "setup: nft table" "$(cat "$FIX/nft.log" 2>/dev/null)"
	grep -q 'add rule inet keepalived_ha input ip protocol 112 accept' "$FIX/nft.log" 2>/dev/null \
		&& ok "setup: VRRP protocol 112 rule added" || no "setup: nft rule" "$(cat "$FIX/nft.log" 2>/dev/null)"
	cleanup
}

t_setup_firewall_idempotent() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option interface 'br-lan'
EOF
	: > "$FIX/nft.log"
	KA_SYSCTL_FILE="$FIX/sysctl.conf" NFT_LOG="$FIX/nft.log" NFT_STATE=present \
		dash "$BIN/setup.sh" >/dev/null 2>&1
	! grep -q 'add table\|add chain\|add rule' "$FIX/nft.log" 2>/dev/null \
		&& ok "setup: firewall assertion is idempotent" || no "setup: firewall idempotent" "$(cat "$FIX/nft.log")"
	cleanup
}

# -------------------------------------------------------------- migration ----
t_migrate_legacy() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option role 'main'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '51'
config main 'main'
	option peer_ip '192.168.1.3'
	option priority '50'
	option control_openclash '1'
EOF
	: > "$FIX/set.log"
	KA_DRY_RUN=1 UCI_SET_LOG="$FIX/set.log" dash "$ROOT/files/etc/uci-defaults/90_luci-app-keepalived-ha" >/dev/null 2>&1
	grep -q 'keepalived-ha.general.vrrp_version=2' "$FIX/set.log" \
		&& ok "migrate: legacy config keeps VRRPv2" || no "migrate: keeps v2" "$(cat "$FIX/set.log")"
	grep -q 'keepalived-ha.general.auth_type=PASS' "$FIX/set.log" \
		&& ok "migrate: legacy config keeps PASS auth" || no "migrate: keeps PASS" ""
	grep -q 'keepalived-ha.general.priority=50' "$FIX/set.log" \
		&& ok "migrate: priority carried over" || no "migrate: priority" ""
	cleanup
}

t_migrate_fresh() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option vip '192.168.1.5'
	option vrrp_version '3'
EOF
	: > "$FIX/set.log"
	KA_DRY_RUN=1 UCI_SET_LOG="$FIX/set.log" dash "$ROOT/files/etc/uci-defaults/90_luci-app-keepalived-ha" >/dev/null 2>&1
	# Backfilling missing defaults is fine; silently downgrading a modern
	# configuration to VRRPv2 is not.
	grep -q 'vrrp_version=2' "$FIX/set.log" \
		&& no "migrate: fresh install must not force VRRPv2" "$(cat "$FIX/set.log")" \
		|| ok "migrate: fresh install keeps the configured VRRP version"
	cleanup
}


# ------------------------------------------------------- static analysis ----
shell_files() {
	find "$ROOT/files" -type f | while read -r f; do
		case "$f" in
			*.js|*.json|*.py|*.md) continue ;;
		esac
		head -n 1 "$f" 2>/dev/null | grep -q 'sh' && printf '%s\n' "$f"
	done
}

t_static_posix_syntax() {
	bad=""
	for f in $(shell_files); do
		dash -n "$f" 2>/dev/null || bad="$bad $f"
	done
	[ -z "$bad" ] && ok "static: all shell files parse under dash" || no "static: POSIX syntax" "failing:$bad"
}

t_static_no_bashisms() {
	bad=$(for f in $(shell_files); do
		grep -nE '\[\[|=~|/dev/tcp|^[[:space:]]*function[[:space:]]|echo -e' "$f" 2>/dev/null | sed "s|^|$f:|"
	done)
	[ -z "$bad" ] && ok "static: no bashisms in shell code" || no "static: no bashisms" "$bad"
}

t_static_js_syntax() {
	bad=""
	for f in "$ROOT"/files/htdocs/luci-static/resources/view/keepalived-ha/*.js; do
		node --check "$f" >/dev/null 2>&1 || bad="$bad $(basename "$f")"
	done
	[ -z "$bad" ] && ok "static: LuCI JS views parse" || no "static: JS syntax" "failing:$bad"
}

t_static_json() {
	bad=""
	for f in "$ROOT"/files/usr/share/luci/menu.d/*.json "$ROOT"/files/usr/share/rpcd/acl.d/*.json; do
		python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$f" 2>/dev/null || bad="$bad $(basename "$f")"
	done
	[ -z "$bad" ] && ok "static: menu.d and acl.d are valid JSON" || no "static: JSON" "failing:$bad"
}

t_lint_generated_config() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '51'
	option unicast '1'
	option peer_ip '192.168.1.3'
	option peer_ip6 'fd00::3'
	option vip6 'fd00::5'
	option check_targets 'ping:223.5.5.5'
EOF
	gen --stdout
	[ "$RC" = "0" ] || { no "lint: generated config is accepted by keepalived grammar" "$ERR"; return; }
	printf '%s' "$OUT" > "$FIX/gen.conf"
	if python3 "$ROOT/tests/lib/lint_keepalived_conf.py" "$FIX/gen.conf" >/dev/null 2>&1; then
		ok "lint: generated config passes the keepalived directive whitelist"
	else
		no "lint: generated config rejected" "$(python3 "$ROOT/tests/lib/lint_keepalived_conf.py" "$FIX/gen.conf")"
	fi
	cleanup
}

t_lint_rejects_bogus_directive() {
	fixture
	cat > "$FIX/bad.conf" <<'EOF'
vrrp_instance VI_1 {
	state MASTER
	interface br-lan
	virtual_router_id 51
	priority 50
	advert_int 1
	version 2
	control_openclash 1
	virtual_ipaddress {
		192.168.1.5/24
	}
}
EOF
	python3 "$ROOT/tests/lib/lint_keepalived_conf.py" "$FIX/bad.conf" >/dev/null 2>&1
	[ "$?" != "0" ] && ok "lint: rejects the v1 'control_openclash' directive" \
		|| no "lint: bogus directive not caught" ""
	cleanup
}



t_status_reads_genconf_sidecar() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option role 'main'
	option vip '192.168.1.5'
	option interface 'br-lan'
	option vrid '51'
	option priority '50'
EOF
	gen
	[ "$RC" = "0" ] || { no "status: sidecar round trip" "$ERR"; return; }
	printf 'state=MASTER\nts=%s\n' "$(date +%s)" > "$KA_STATE_DIR/VI_LAN.state"
	IP_ADDRS="br-lan 4 192.168.1.1/24;br-lan 4 192.168.1.5/24" \
		dash "$BIN/status.sh" --json > "$FIX/status.json" 2>/dev/null
	python3 - "$FIX/status.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
i = d["instances"][0]
assert i["name"] == "VI_LAN", i
assert i["vip"] == "192.168.1.5", i
assert i["vrid"] == 51, i
assert i["priority"] == 50, i
assert i["bound"] is True, i
EOF
	[ "$?" = "0" ] && ok "status: parses the genconf sidecar without field shifting" \
		|| no "status: sidecar round trip" "$(cat "$FIX/status.json")"
	cleanup
}


t_genconf_missing_iface_exit3() {
	fixture
	cat > "$UCI_CONFIG" <<'EOF'
config general 'general'
	option vip '192.168.1.5'
	option interface 'br-missing'
	option vrid '51'
EOF
	gen --check
	[ "$RC" = "3" ] && ok "genconf: missing interface exits 3 (retryable at boot)" \
		|| no "genconf: missing interface exit code" "got $RC: $ERR"
	cleanup
}

t_setup_rp_filter_roundtrip() {
	fixture
	mkdir -p "$FIX/proc/br-lan"
	printf '1\n' > "$FIX/proc/br-lan/rp_filter"
	: > "$FIX/sysctl.log"
	cat > "$UCI_CONFIG" <<EOF
config general 'general'
	option interface 'br-lan'
	option anti_rp_filter '1'
EOF
	KA_SYSCTL_FILE="$FIX/sysctl.conf" KA_RP_FILTER_DIR="$FIX/proc" SYSCTL_LOG="$FIX/sysctl.log" \
		NFT_STATE=present dash "$BIN/setup.sh" >/dev/null 2>&1
	grep -q 'net.ipv4.conf.br-lan.rp_filter=2' "$FIX/sysctl.log" 2>/dev/null \
		&& [ "$(cat "$KA_STATE_DIR/rp_filter.br-lan" 2>/dev/null)" = "1" ] \
		&& ok "setup: rp_filter loosened and original value remembered" \
		|| no "setup: rp_filter apply" "$(cat "$FIX/sysctl.log" 2>/dev/null)"

	: > "$FIX/sysctl.log"
	cat > "$UCI_CONFIG" <<EOF
config general 'general'
	option interface 'br-lan'
	option anti_rp_filter '0'
EOF
	KA_SYSCTL_FILE="$FIX/sysctl.conf" KA_RP_FILTER_DIR="$FIX/proc" SYSCTL_LOG="$FIX/sysctl.log" \
		NFT_STATE=present dash "$BIN/setup.sh" >/dev/null 2>&1
	grep -q 'net.ipv4.conf.br-lan.rp_filter=1' "$FIX/sysctl.log" 2>/dev/null \
		&& [ ! -f "$KA_STATE_DIR/rp_filter.br-lan" ] \
		&& ok "setup: disabling anti_rp_filter restores the original value" \
		|| no "setup: rp_filter restore" "$(cat "$FIX/sysctl.log" 2>/dev/null)"
	cleanup
}

t_js_views_render() {
	fixture
	if ! command -v node >/dev/null 2>&1; then
		ok "luci-js: skipped (node not available)"
		cleanup
		return
	fi
	if node "$ROOT/tests/js/run.js" > "$FIX/js.out" 2>&1; then
		ok "luci-js: four views render, wire buttons and call uci.apply"
	else
		no "luci-js: view render" "$(tail -n 6 "$FIX/js.out")"
	fi
	cleanup
}

t_ci_workflow() {
	if [ ! -f "$ROOT/.github/workflows/build.yml" ]; then
		no "ci: workflow file exists" "missing"
		return
	fi
	if command -v ruby >/dev/null 2>&1; then
		out=$(ruby -ryaml -e '
			d = YAML.load_file(ARGV[0])
			j = d["jobs"]["build"]
			v = j["strategy"]["matrix"]["version"]
			raise "matrix versions" unless v.include?("23.05.5") && v.include?("24.10.0")
			s = j["steps"].map { |x| x["name"] }
			raise "Download SDK step" unless s.include?("Download SDK")
			raise "zstd dependency" unless s.include?("Install build dependencies")
			raise "dynamic sdk url" unless File.read(ARGV[0]).include?("openwrt-sdk-[^\"]*")
		' "$ROOT/.github/workflows/build.yml" 2>&1)
		if [ "$?" = "0" ]; then
			ok "ci: workflow parses, matrix and SDK resolution are sane"
		else
			no "ci: workflow invalid" "$out"
		fi
	else
		grep -q '23.05.5' "$ROOT/.github/workflows/build.yml" \
			&& grep -q 'Download SDK' "$ROOT/.github/workflows/build.yml" \
			&& ok "ci: workflow contains expected steps (ruby unavailable, shallow check)" \
			|| no "ci: workflow content" "missing expected steps"
	fi
}


t_shellcheck() {
	fixture
	sc=$(command -v shellcheck 2>/dev/null)
	[ -n "$sc" ] || sc="$SHELLCHECK"
	if [ -z "$sc" ] || ! "$sc" --version >/dev/null 2>&1; then
		ok "shellcheck: skipped (binary not available)"
		cleanup
		return
	fi
	out=$("$sc" -s sh -S warning -e SC2034 -f gcc $(shell_files) 2>&1)
	if [ -z "$out" ]; then
		ok "shellcheck: no warnings in the shipped scripts"
	else
		no "shellcheck: warnings found" "$(printf '%s' "$out" | head -n 5)"
	fi
	cleanup
}

# ------------------------------------------------------------- packaging ----
t_makefile_paths() {
	listed=$(grep -o '\./files/[^[:space:]]*' "$ROOT/Makefile" | sed 's|^\./||' | sort -u)
	actual=$(cd "$ROOT" && find files -type f | sort)
	missing=""
	for f in $listed; do
		[ -f "$ROOT/$f" ] || missing="$missing $f"
	done
	orphan=""
	for f in $actual; do
		printf '%s' "$listed" | grep -qx "$f" || orphan="$orphan $f"
	done
	if [ -z "$missing" ] && [ -z "$orphan" ]; then
		ok "packaging: every installed file exists and nothing is orphaned"
	else
		no "packaging: Makefile install list matches files/" "missing:$missing orphan:$orphan"
	fi
}

t_version_consistency() {
	mv=$(sed -n 's/^PKG_VERSION:=//p' "$ROOT/Makefile")
	kv=$(sed -n 's/^KA_VERSION="//p' "$ROOT/files/usr/libexec/keepalived-ha/lib.sh" | tr -d '"')
	[ -n "$mv" ] && [ "$mv" = "$kv" ] && ok "packaging: PKG_VERSION matches KA_VERSION ($mv)" \
		|| no "packaging: version mismatch" "Makefile=$mv lib.sh=$kv"
}

# ------------------------------------------------------------------- main ---
printf 'TAP version 13\n'
for fn in $(grep -o '^t_[a-z0-9_]*' "$0" | sed 's/^t_//'); do
	if [ -n "$PATTERN" ] && ! printf '%s' "$fn" | grep -q "$PATTERN"; then
		continue
	fi
	"t_$fn"
done

printf '\n1..%d\n' "$TOTAL"
printf '# pass %d, fail %d\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
	printf '# failed:%s\n' "$FAILED_NAMES"
	exit 1
fi
exit 0
