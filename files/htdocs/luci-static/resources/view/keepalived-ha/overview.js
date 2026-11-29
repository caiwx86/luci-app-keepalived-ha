'use strict';
'require view';
'require fs';
'require poll';
'require ui';

var STATUS_CMD = '/usr/libexec/keepalived-ha/status.sh';
var INITD = '/etc/init.d/keepalived-ha';

// 65 -> 1m 5s, 3725 -> 1h 2m, 90061 -> 1d 1h; at most two units.
function fmtDuration(sec) {
	sec = parseInt(sec, 10);
	if (!(sec > 0))
		return '0s';
	var d = Math.floor(sec / 86400);
	var h = Math.floor((sec % 86400) / 3600);
	var m = Math.floor((sec % 3600) / 60);
	var s = sec % 60;
	var parts = [];
	if (d) parts.push(d + 'd');
	if (h) parts.push(h + 'h');
	if (m) parts.push(m + 'm');
	if (s || parts.length === 0) parts.push(s + 's');
	return parts.slice(0, 2).join(' ');
}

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

function readStatus() {
	return fs.exec(STATUS_CMD, [ '--json' ]).then(function (res) {
		if (res.code !== 0)
			throw new Error((res.stderr || '').trim() || 'status.sh exited with ' + res.code);
		return JSON.parse(res.stdout || '{}');
	});
}

function badge(text, kind) {
	var color = { ok: '#2e7d32', bad: '#c62828', warn: '#ef6c00', idle: '#616161' }[kind] || '#616161';
	return E('span', { 'style': 'color:%s;font-weight:bold'.format(color) }, [ text ]);
}

function row(label, value) {
	// E() only flattens one level: a nested array would be stringified into
	// "[object HTMLSpanElement]", so append the elements one by one.
	var kids = [ E('strong', {}, [ label + ': ' ]) ];
	if (Array.isArray(value))
		kids = kids.concat(value);
	else
		kids.push(value);
	return E('div', { 'style': 'margin:.3em 0' }, kids);
}

return view.extend({
	load: function () {
		return readStatus().catch(function (e) { return { error: String(e.message || e) }; });
	},

	refresh: function () {
		var self = this;
		return readStatus().then(function (st) {
			if (!self.statusNode || !self.statusNode.parentNode)
				return;
			var node = self.renderStatus(st);
			self.statusNode.parentNode.replaceChild(node, self.statusNode);
			self.statusNode = node;
		}).catch(function () { /* keep the last known state */ });
	},

	handleAction: function (action) {
		var self = this;
		return fs.exec(INITD, [ action ]).then(function (res) {
			if (res.code !== 0)
				throw new Error((res.stderr || '').trim() || 'init script failed');
			ui.addNotification(null, E('p', {}, T('已执行：', 'Issued: ') + action), 'info');
			return self.refresh();
		}).catch(function (e) {
			ui.addNotification(null, E('p', {}, String(e.message || e)), 'danger');
		});
	},

	vipWarning: function (cfg) {
		if (!cfg.vip || !cfg.subnet || cfg.subnet.indexOf('/') < 0)
			return '';
		var parts = cfg.subnet.split('/');
		var bits = parseInt(parts[1], 10);
		if ([ 8, 16, 24 ].indexOf(bits) < 0)
			return '';
		var n = bits / 8;
		var net = parts[0].split('.').slice(0, n).join('.');
		var vip = String(cfg.vip).split('.').slice(0, n).join('.');
		if (net === vip)
			return '';
		return T('VIP 不在接口子网（' + cfg.subnet + '）内，LAN 客户端无法访问',
			'VIP is outside the interface subnet (' + cfg.subnet + '); LAN clients cannot reach it');
	},

	peerValue: function (peer) {
		var state;
		if (peer.alive === true)
			state = badge(T('在线', 'up'), 'ok');
		else if (peer.alive === false)
			state = badge(T('离线', 'down'), 'bad');
		else
			state = badge(T('未知', 'unknown'), 'idle');
		return [ (peer.ip || '-') + ' ', state ];
	},

	renderStatus: function (st) {
		if (st.error) {
			var hint = /permission|denied|权限/i.test(st.error)
				? E('p', { 'style': 'color:#616161' }, [ T(
					'提示：这是 rpcd 拒绝执行状态脚本。请确认已安装最新版本，并执行 /etc/init.d/rpcd restart 后刷新页面。',
					'Hint: rpcd denied the status script. Make sure the latest package is installed, then run /etc/init.d/rpcd restart and reload this page.') ])
				: '';
			return E('div', { 'class': 'cbi-section' }, [
				E('p', {}, T('无法读取状态：', 'Cannot read status: ') + st.error),
				hint
			]);
		}

		var svc = st.service || {};
		var cfg = st.config || {};
		var peer = st.peer || {};
		var checks = st.checks || {};
		var fw = st.firewall || {};
		var nodes = [];

		var vipWarn = this.vipWarning(cfg);

		var running = !!svc.running;
		var stateColor = running ? '#2e7d32' : '#c62828';
		var instName = (st.instances && st.instances[0] && st.instances[0].name) || '-';

		function stat(label, value) {
			var kids = Array.isArray(value) ? value : [ value ];
			return E('div', {}, [
				E('div', { 'style': 'font-size:12px;opacity:.62;margin-bottom:4px' }, [ label ]),
				E('div', { 'style': 'font-size:14px;font-weight:600;display:flex;align-items:center;gap:6px' }, kids)
			]);
		}

		nodes.push(E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ T('运行状态', 'Service status') ]),
			(vipWarn ? E('p', { 'style': 'color:#c62828;font-weight:bold' }, [ vipWarn ]) : ''),
			E('div', { 'style': 'display:flex;align-items:center;justify-content:space-between;gap:24px;padding:2px 0 16px;border-bottom:1px solid rgba(128,128,128,.22)' }, [
				E('div', { 'style': 'display:flex;align-items:center;gap:14px;min-width:0' }, [
					E('span', { 'style': 'width:12px;height:12px;border-radius:50%;flex:none;background:%s;box-shadow:0 0 0 4px %s22'.format(stateColor, stateColor) }),
					E('div', { 'style': 'min-width:0' }, [
						E('div', { 'style': 'font-size:22px;font-weight:700;line-height:1.2' }, [ running ? T('运行中', 'Running') : T('已停止', 'Stopped') ]),
						E('div', { 'style': 'font-size:13px;opacity:.62;margin-top:3px' }, [ T('角色 ', 'Role ') + (cfg.role || '-') + ' · ' + T('实例 ', 'Instance ') + instName ])
					])
				]),
				E('div', { 'style': 'text-align:right;flex:none' }, [
					E('div', { 'style': 'font-size:12px;opacity:.62' }, [ 'VIP' ]),
					E('div', { 'style': 'font-size:20px;font-weight:700;line-height:1.3' }, [
						cfg.vip || '-',
						E('span', { 'style': 'font-size:12px;font-weight:400;opacity:.62;margin-left:4px' }, [ '@ ' + (cfg.interface || '-') ])
					])
				])
			]),
			E('div', { 'style': 'display:flex;gap:40px;flex-wrap:wrap;padding-top:14px' }, [
				stat(T('对端', 'Peer'), this.peerValue(peer)),
				stat(T('防火墙放行 VRRP', 'VRRP firewall'), fw.vrrp ? badge(T('已放行', 'present'), 'ok') : badge(T('缺失', 'missing'), 'bad')),
				stat(T('健康检查', 'Health checks'), checks.ok === true ? badge(T('正常', 'healthy'), 'ok') : (checks.ok === false ? badge(T('异常', 'failing'), 'bad') : badge(T('未配置', 'not configured'), 'idle')))
			]),
			(st.splitbrain ? E('p', { 'style': 'color:#c62828;font-weight:bold;margin-top:10px' }, [ T('检测到脑裂风险：收到来自其它 Master 的 VRRP 通告', 'Split-brain suspected: VRRP advertisements from a foreign master') ]) : '')
		]));

		var rows = (st.instances || []).map(function (i) {
			return E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td' }, [ i.name ]),
				E('td', { 'class': 'td' }, [ i.interface ]),
				E('td', { 'class': 'td' }, [ i.vip || '-' ]),
				E('td', { 'class': 'td' }, [ String(i.vrid) ]),
				E('td', { 'class': 'td' }, [ String(i.priority) ]),
				E('td', { 'class': 'td' }, [ i.state === 'MASTER' ? badge('MASTER', 'ok') : badge(i.state, 'idle') ]),
				E('td', { 'class': 'td' }, [ i.bound ? badge(T('已绑定', 'bound'), 'ok') : badge(T('未绑定', 'not bound'), 'warn') ]),
				E('td', { 'class': 'td' }, [ fmtDuration(i.since) ])
			]);
		});

		nodes.push(E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ T('VRRP 实例', 'VRRP instances') ]),
			E('table', { 'class': 'table' }, [
				E('tr', { 'class': 'tr table-titles' }, [
					E('th', { 'class': 'th' }, [ T('实例', 'Instance') ]),
					E('th', { 'class': 'th' }, [ T('接口', 'Interface') ]),
					E('th', { 'class': 'th' }, [ 'VIP' ]),
					E('th', { 'class': 'th' }, [ 'VRID' ]),
					E('th', { 'class': 'th' }, [ T('优先级', 'Priority') ]),
					E('th', { 'class': 'th' }, [ T('状态', 'State') ]),
					E('th', { 'class': 'th' }, [ T('VIP 绑定', 'VIP bound') ]),
					E('th', { 'class': 'th' }, [ T('持续', 'Held') ])
				])
			].concat(rows.length ? rows : [ E('tr', { 'class': 'tr' }, [ E('td', { 'class': 'td', 'colspan': 8 }, [ T('暂无实例', 'no instances yet') ]) ]) ]))
		]));

		return E('div', {}, nodes);
	},

	render: function (data) {
		var self = this;
		this.statusNode = this.renderStatus(data);

		var buttons = E('div', { 'class': 'cbi-page-actions' }, [
			E('button', {
				'class': 'cbi-button cbi-button-apply',
				'click': ui.createHandlerFn(this, function () { return self.handleAction('restart'); })
			}, [ T('重启服务', 'Restart') ]),
			E('button', {
				'class': 'cbi-button cbi-button-reset',
				'click': ui.createHandlerFn(this, function () { return self.handleAction('stop'); })
			}, [ T('停止服务', 'Stop') ]),
			E('button', {
				'class': 'cbi-button cbi-button-action',
				'click': ui.createHandlerFn(this, function () { return self.handleAction('start'); })
			}, [ T('启动服务', 'Start') ]),
			E('button', {
				'class': 'cbi-button',
				'click': ui.createHandlerFn(this, function () { return self.refresh(); })
			}, [ T('立即刷新', 'Refresh') ])
		]);

		poll.add(L.bind(this.refresh, this), 5);

		return E('div', {}, [ this.statusNode, buttons ]);
	},

	// Status page only: suppress LuCI's standard Save/Apply footer.
	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
