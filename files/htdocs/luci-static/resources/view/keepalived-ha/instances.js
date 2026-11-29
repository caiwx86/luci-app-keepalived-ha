'use strict';
'require view';
'require form';
'require fs';
'require uci';
'require ui';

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

return view.extend({
	load: function () {
		return uci.load('keepalived-ha');
	},

	render: function () {
		var map = new form.Map('keepalived-ha', T('多 VLAN 实例', 'Multi-VLAN instances'),
			T('附加的 VRRP 实例，每个 VLAN 一个，VRID 必须互不相同。主实例在上面的“设置”页。',
			  'Extra VRRP instances, one per VLAN; VRIDs must be unique. The primary instance lives on the Settings page.'));

		var s = map.section(form.GridSection, 'instance', T('附加实例', 'Additional instances'));
		s.addremove = true;
		s.anonymous = true;
		s.addbtntitle = T('添加实例', 'Add instance');

		var o = s.option(form.Flag, 'enabled', T('启用', 'Enabled'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'interface', T('接口', 'Interface'));
		o.rmempty = false;

		o = s.option(form.Value, 'vip', T('VIP (IPv4)', 'VIP (IPv4)'));
		o.datatype = 'ip4addr';

		o = s.option(form.Value, 'vip6', T('VIP (IPv6)', 'VIP (IPv6)'));

		o = s.option(form.Value, 'vrid', T('VRID', 'VRID'));
		o.datatype = 'range(1,255)';
		o.rmempty = false;

		o = s.option(form.Value, 'priority', T('优先级', 'Priority'));
		o.datatype = 'range(1,254)';

		o = s.option(form.Value, 'peer_ip', T('对端 IP', 'Peer address'));
		o.datatype = 'ip4addr';

		o = s.option(form.Value, 'vip_prefix', T('掩码长度', 'Prefix length'));
		o.datatype = 'range(1,32)';

		this.map = map;
		return map.render();
	},

	commit: function () {
		return this.map.save().then(function () {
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
	}
});
