'use strict';
'require view';
'require form';
'require fs';
'require uci';
'require ui';
'require tools.widgets as widgets';

var INITD = '/etc/init.d/keepalived-ha';

function T(zh, en) {
	var lang = '';
	if (typeof L !== 'undefined' && L.env && (L.env.lang || L.env.language))
		lang = L.env.lang || L.env.language;
	else if (typeof document !== 'undefined' && document.documentElement)
		lang = document.documentElement.getAttribute('lang') || '';
	else if (typeof navigator !== 'undefined')
		lang = navigator.language || '';
	return String(lang).toLowerCase().indexOf('zh') === 0 ? zh : en;
}

// Probe the targets currently entered in the form before anything is written
// to UCI. Returns null when they are reachable (or empty), otherwise a short
// failure description for the notification.
function probeTargets() {
	var row = document.getElementById('cbi-keepalived-ha-general-check_targets');
	var input = row ? row.querySelector('input') : null;
	var targets = input ? String(input.value || '').trim() : '';

	if (!targets)
		return Promise.resolve(null);

	var mrow = document.getElementById('cbi-keepalived-ha-general-check_mode');
	var msel = mrow ? mrow.querySelector('select') : null;
	var mode = msel ? msel.value : 'any';

	return fs.exec('/usr/libexec/keepalived-ha/check.sh', [ '--targets', targets, '--mode', mode ])
		.then(function (res) {
			if (res.code === 0)
				return null;
			var out = String(res.stdout || '').replace(/\s+/g, ' ').trim();
			return out || T('目标无响应', 'no response');
		})
		.catch(function () {
			return T('健康检查脚本执行失败', 'health check script failed');
		});
}

return view.extend({
	load: function () {
		return uci.load('keepalived-ha');
	},

	commit: function () {
		var self = this;
		return probeTargets().then(function (fail) {
			if (fail !== null)
				throw new Error(T('检查目标不可达：', 'Check targets unreachable: ') + fail + ' ' +
					T('请更换检查目标后再保存。', 'Change them before saving.'));
			return self.map.save();
		}).then(function () {
			// uci.apply() returns ENODATA when nothing changed (e.g. the user
			// pressed Save & Apply twice); treat that as success.
			if (Object.keys(uci.changes()).length === 0)
				return;
			return uci.apply();
		});
	},

	handleSave: function () {
		return this.commit().then(function () {
			ui.addNotification(null, E('p', {}, T('已保存', 'Saved')), 'info');
		}).catch(function (e) {
			ui.addNotification(null, E('p', {}, String(e.message || e)), 'danger');
		});
	},

	handleSaveApply: function () {
		return this.commit().then(function () {
			return fs.exec(INITD, [ 'reload' ]);
		}).then(function (res) {
			if (res.code !== 0)
				throw new Error((res.stderr || '').trim() || T('配置校验失败，服务未重载', 'Validation failed, service not reloaded'));
			ui.addNotification(null, E('p', {}, T('配置已保存并生效', 'Configuration saved and applied')), 'info');
		}).catch(function (e) {
			ui.addNotification(null, E('p', {}, String(e.message || e)), 'danger');
		});
	},

	handleReset: function () {
		return this.map.reset();
	},

	render: function () {
		var initialRole = uci.get('keepalived-ha', 'general', 'role') || 'main';
		var map = new form.Map('keepalived-ha', T('Keepalived 高可用', 'Keepalived HA'),
			T('默认显示“基本参数”，其余模块点击标签页展开。保存并应用会先校验再平滑重载，不会中断 VIP。',
			  'Basics are shown first, every other group is one click away. Save & Apply validates and reloads keepalived without dropping the VIP.'));

		var s = map.section(form.NamedSection, 'general', 'general');
		s.anonymous = true;

		// Only the basics are visible at first, the rest is one click away.
		s.tab('basic', T('基本参数', 'Basics'));
		s.tab('health', T('健康检查', 'Health checks'),
			T('检查不通过时降低自身优先级，让对端接管 VIP（真正的高可用）',
			  'When a check fails this node lowers its priority so the peer can take over the VIP.'));
		s.tab('service', T('服务联动', 'Service control'));
		s.tab('notify', T('通知', 'Notifications'));
		s.tab('advanced', T('高级', 'Advanced'));

		var o = s.taboption('basic', form.Flag, 'enabled', T('启用服务', 'Enable service'));
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('basic', form.ListValue, 'role', T('角色', 'Role'));
		o.value('main', T('主路由（备机持有 VIP 时优先级较低）', 'Main router (lower priority)'));
		o.value('peer', T('从路由（默认持有 VIP）', 'Peer router (holds the VIP by default)'));
		o.default = 'main';
		// Keep the priority in sync with the role while the user has not
		// entered a custom value (it still holds the other role's default).
		o.onchange = function (ev, section_id, value) {
			var row = document.getElementById('cbi-keepalived-ha-general-priority');
			var input = row ? row.querySelector('input') : null;
			if (!input)
				return;
			var next = (value === 'peer') ? '150' : '50';
			var other = (value === 'peer') ? '50' : '150';
			var cur = String(input.value || '');
			if (cur === '' || cur === other)
				input.value = next;
		};

		o = s.taboption('basic', widgets.DeviceSelect, 'interface', T('接口', 'Interface'));
		o.noaliases = true;
		o.nocreate = true;
		o.default = 'br-lan';
		o.rmempty = false;
		o.description = T('承载 VIP 的接口，下拉列表来自本机实际网口',
			'Interface carrying the VIP; the list is read from the device');

		o = s.taboption('basic', form.Value, 'vip', T('虚拟 IP（VIP）', 'Virtual IP'));
		o.default = '192.168.1.5';
		o.rmempty = false;
		o.description = T('必须是第三个地址，不能等于任一节点的真实 IP', 'Must be a third address, never a real router address');

		o = s.taboption('basic', form.Value, 'vip_prefix', T('VIP 掩码长度', 'VIP prefix length'));
		o.default = '24';
		o.datatype = 'range(1,32)';

		o = s.taboption('basic', form.Flag, 'ipv6', T('启用 IPv6 VIP', 'Enable IPv6 VIP'));
		o.default = '0';
		o.description = T('启用后才显示 IPv6 参数，并生成 native_ipv6 实例', 'Shows the IPv6 fields and generates a native_ipv6 instance');

		o = s.taboption('basic', form.Value, 'vip6', T('IPv6 虚拟 IP', 'IPv6 virtual IP'));
		o.depends('ipv6', '1');
		o.description = T('例如 fd00::5，会生成一个独立的 native_ipv6 实例', 'e.g. fd00::5; a separate native_ipv6 instance is generated');

		o = s.taboption('basic', form.Value, 'vip6_prefix', T('IPv6 掩码长度', 'IPv6 prefix length'));
		o.default = '64';
		o.datatype = 'range(1,128)';
		o.depends('ipv6', '1');

		o = s.taboption('basic', form.Value, 'vrid', T('VRID', 'VRID'));
		o.default = '51';
		o.datatype = 'range(1,255)';
		o.description = T('两端必须一致', 'Must match on both nodes');

		o = s.taboption('basic', form.Value, 'priority', T('优先级', 'Priority'));
		o.datatype = 'range(1,254)';
		// Default follows the role: peer 150, main 50.
		o.default = (initialRole === 'peer') ? '150' : '50';
		o.description = T('数值大的一方持有 VIP；默认主路由 50、从路由 150',
			'The higher priority holds the VIP; defaults: main 50, peer 150');

		o = s.taboption('basic', form.Value, 'advert_int', T('通告间隔（秒）', 'Advert interval (s)'));
		o.default = '1';
		o.datatype = 'range(1,10)';

		o = s.taboption('basic', form.ListValue, 'vrrp_version', T('VRRP 版本', 'VRRP version'));
		o.value('3', 'VRRPv3');
		o.value('2', 'VRRPv2 (支持 PASS/AH 认证)');
		o.default = '3';
		o.description = T('两端必须一致，否则会双主', 'Must match on both nodes or both become MASTER');

		o = s.taboption('basic', form.ListValue, 'auth_type', T('认证方式', 'Authentication'));
		o.value('none', T('无', 'none'));
		o.value('PASS', 'PASS (v2)');
		o.value('AH', 'AH (v2)');
		o.default = 'none';
		o.depends('vrrp_version', '2');

		o = s.taboption('basic', form.Value, 'auth_pass', T('认证密码', 'Auth password'));
		o.depends('vrrp_version', '2');
		o.description = T('最多 8 位字母或数字', 'Up to 8 letters or digits');

		o = s.taboption('basic', form.Flag, 'preempt', T('允许抢占', 'Preemption'));
		o.default = '1';
		o.description = T('关闭后优先级高的一侧不会主动抢回 VIP', 'When off, a higher priority node will not take the VIP back');

		o = s.taboption('basic', form.Value, 'preempt_delay', T('抢占延迟（秒）', 'Preemption delay (s)'));
		o.default = '30';
		o.datatype = 'range(0,3600)';
		o.description = T('默认 30 秒，用于吸收重启后的抖动', 'Defaults to 30s, absorbs flapping after a reboot');

		o = s.taboption('basic', form.Flag, 'unicast', T('单播模式', 'Unicast mode'));
		o.default = '0';
		o.description = T('交换机 IGMP snooping 或 AP 隔离导致组播不通时启用', 'Enable when IGMP snooping or AP isolation blocks multicast');

		o = s.taboption('basic', form.Value, 'peer_ip', T('对端 IPv4 地址', 'Peer IPv4 address'));
		o.datatype = 'ip4addr';
		o.description = T('单播模式的通告目标，同时用于对端可达性显示', 'Unicast target and peer reachability display');

		o = s.taboption('basic', form.Value, 'peer_ip6', T('对端 IPv6 地址', 'Peer IPv6 address'));
		o.datatype = 'ip6addr';
		o.depends({ unicast: '1', ipv6: '1' });
		o.description = T('仅单播 + IPv6 时使用', 'Only used in unicast + IPv6 mode');

		o = s.taboption('basic', form.Value, 'instance_name', T('实例名', 'Instance name'));
		o.default = 'VI_LAN';

		// ------------------------------------------------------------ health --
		o = s.taboption('health', form.Value, 'check_targets', T('检查目标', 'Check targets'));
		o.default = 'ping:223.5.5.5,ping:119.29.29.29';
		o.description = T('默认 ping 两个公共 DNS；格式：ping:1.1.1.1, tcp:1.1.1.1:53, http:http://x/health, cmd:pgrep -f openclash',
			'Defaults to two public DNS; format: ping:1.1.1.1, tcp:1.1.1.1:53, http:http://x/health, cmd:pgrep -f openclash');

		o = s.taboption('health', form.ListValue, 'check_mode', T('判定方式', 'Check mode'));
		o.value('all', T('全部通过才算健康', 'All must pass'));
		o.value('any', T('任一通过即健康', 'Any one is enough'));
		o.default = 'any';

		o = s.taboption('health', form.Value, 'check_interval', T('检查间隔（秒）', 'Check interval (s)'));
		o.default = '3';
		o.datatype = 'range(2,60)';
		o.description = T('推荐 3 秒；间隔越小切换越快，也越容易误判',
			'3s is recommended; shorter detects faster but flaps more easily');

		o = s.taboption('health', form.Value, 'check_timeout', T('单次超时（秒）', 'Per-check timeout (s)'));
		o.default = '2';
		o.datatype = 'range(1,10)';
		o.description = T('探测并行执行，实际超时会被限制在“检查间隔 - 1”秒内',
			'Probes run in parallel; the effective timeout is capped at interval-1');

		o = s.taboption('health', form.Value, 'fail_threshold', T('失败次数', 'Fail threshold'));
		o.default = '3';
		o.datatype = 'range(1,20)';

		o = s.taboption('health', form.Value, 'recover_threshold', T('恢复次数', 'Rise threshold'));
		o.default = '2';
		o.datatype = 'range(1,20)';

		o = s.taboption('health', form.Value, 'health_weight', T('降权值', 'Priority weight'));
		o.default = '-110';
		o.datatype = 'range(-250,0)';
		o.description = T('必须让“优先级+降权值”低于对端优先级，否则检查失败也不会切换',
			'Priority + weight must stay below the peer priority, otherwise a failing check cannot trigger failover.');

		// ----------------------------------------------------------- service --
		o = s.taboption('service', form.Flag, 'control_service', T('启用服务联动', 'Enable service control'));
		o.default = '1';

		o = s.taboption('service', form.Value, 'control_service_name', T('服务名（/etc/init.d/*）', 'Service name'));
		o.default = 'openclash';
		o.depends('control_service', '1');
		o.description = T('成为 MASTER 时启动，回到 BACKUP 时停止', 'Started on MASTER, stopped on BACKUP');

		o = s.taboption('service', form.ListValue, 'control_cmd_master', T('MASTER 动作', 'On MASTER'));
		o.depends('control_service', '1');
		o.value('start', 'start');
		o.value('restart', 'restart');
		o.value('stop', 'stop');
		o.default = 'start';

		o = s.taboption('service', form.ListValue, 'control_cmd_backup', T('BACKUP 动作', 'On BACKUP'));
		o.depends('control_service', '1');
		o.value('stop', 'stop');
		o.value('start', 'start');
		o.value('restart', 'restart');
		o.default = 'stop';

		// ---------------------------------------------------------- notify ----
		o = s.taboption('notify', form.Flag, 'notify_hotplug', T('触发 hotplug 事件', 'Fire hotplug events'));
		o.default = '1';
		o.description = T('脚本放在 /etc/hotplug.d/keepalived-ha/', 'Hooks live in /etc/hotplug.d/keepalived-ha/');

		o = s.taboption('notify', form.Value, 'notify_webhook', T('Webhook 地址', 'Webhook URL'));
		o.default = '';

		o = s.taboption('notify', form.Value, 'notify_webhook_data', T('Webhook 负载', 'Webhook payload'));
		o.default = '{"text":"@HOST@ @INSTANCE@ @STATE@"}';
		o.description = T('支持 @HOST@ @INSTANCE@ @STATE@ 占位符，例如 Telegram 的 sendMessage',
			'Supports @HOST@ @INSTANCE@ @STATE@ placeholders, e.g. Telegram sendMessage');

		// ------------------------------------------------------------ advanced -
		o = s.taboption('advanced', form.Value, 'watchdog_interval', T('看门狗间隔（秒）', 'Watchdog interval (s)'));
		o.default = '10';
		o.datatype = 'range(5,60)';

		o = s.taboption('advanced', form.Flag, 'splitbrain_detect', T('脑裂检测（需要 tcpdump）', 'Split-brain detection (needs tcpdump)'));
		o.default = '0';

		o = s.taboption('advanced', form.Flag, 'anti_rp_filter', T('接口 rp_filter 设为宽松模式', 'Set interface rp_filter to loose mode'));
		o.default = '1';

		o = s.taboption('advanced', form.Flag, 'conntrack', T('MASTER 时执行 conntrackd -c（实验）', 'Run conntrackd -c on MASTER (experimental)'));
		o.default = '0';

		this.map = map;
		return map.render();
	}
});
