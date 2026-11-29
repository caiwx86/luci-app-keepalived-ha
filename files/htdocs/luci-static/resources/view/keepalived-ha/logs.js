'use strict';
'require view';
'require fs';
'require poll';
'require ui';

var LOGS = '/usr/libexec/keepalived-ha/logs.sh';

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
		return fs.exec(LOGS, [ '300' ]).then(function (r) {
			return r.stdout || '';
		}).catch(function (e) {
			return String(e.message || e);
		});
	},

	refresh: function () {
		var self = this;
		return fs.exec(LOGS, [ '300' ]).then(function (r) {
			if (self.pre)
				self.pre.textContent = r.stdout || '';
		}).catch(function () {});
	},

	render: function (text) {
		var self = this;
		this.pre = E('pre', {
			'style': 'max-height:65vh;overflow:auto;white-space:pre-wrap;font-size:.85em',
			'wrap': 'soft'
		}, [ text || '' ]);

		poll.add(L.bind(this.refresh, this), 10);

		return E('div', {}, [
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ T('运行日志（最近 300 行）', 'Runtime log (last 300 lines)') ]),
				this.pre
			]),
			E('div', { 'class': 'cbi-page-actions' }, [
				E('button', {
					'class': 'cbi-button',
					'click': ui.createHandlerFn(this, function () { return self.refresh(); })
				}, [ T('刷新', 'Refresh') ])
			])
		]);
	},

	// Read-only page: suppress LuCI's standard Save/Apply footer.
	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
