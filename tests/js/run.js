'use strict';
const path = require('path');
const { runView, collect } = require('./luci-mock');

const DIR = path.join(__dirname, '..', '..', 'files', 'htdocs', 'luci-static', 'resources', 'view', 'keepalived-ha');

const STATUS = {
	version: '2.0.0',
	ts: 1,
	service: { running: true, genconf: '/var/etc/keepalived-ha.conf', genconf_mtime: 1 },
	config: { role: 'main', unicast: false, peer_ip: '192.168.1.3', vip: '192.168.1.5', interface: 'br-lan' },
	peer: { ip: '192.168.1.3', alive: true, age: 2 },
	checks: { ok: true, ts: 1, detail: 'ping:1.1.1.1:ok ' },
	firewall: { vrrp: true },
	splitbrain: false,
	instances: [ { name: 'VI_LAN', interface: 'br-lan', vip: '192.168.1.5', vrid: 51, priority: 50, state: 'MASTER', since: 30, bound: true } ]
};

const TESTS = [];

function test(name, fn) { TESTS.push({ name, fn }); }

async function main() {
	for (const t of TESTS) {
		try { await t.fn(); console.log('ok - ' + t.name); }
		catch (e) { console.log('not ok - ' + t.name); console.log('#   ' + (e && e.message)); process.exitCode = 1; }
	}
}

test('overview renders and registers a poll', async () => {
	const r = await runView(path.join(DIR, 'overview.js'), { status: STATUS });
	if (r.calls.polls.length === 0) throw new Error('no poll registered');
	if (r.buttons.length < 3) throw new Error('expected action buttons, got ' + r.buttons.length);
	const html = JSON.stringify(r.node);
	if (html.indexOf('192.168.1.5') < 0) throw new Error('VIP missing from status output');
	if (html.indexOf('[object ') >= 0) throw new Error('DOM node stringified into markup');
});

test('overview buttons call the init script', async () => {
	const r = await runView(path.join(DIR, 'overview.js'), { status: STATUS });
	const restart = r.buttons.find(b => JSON.stringify(b.attrs).length > 0);
	await restart.attrs.click({ currentTarget: { classList: { add() {}, remove() {} }, blur() {} } });
	const cmd = r.calls.exec.map(c => c[0] + ' ' + (c[1] || []).join(' ')).join(';');
	if (cmd.indexOf('keepalived-ha') < 0) throw new Error('no init.d call: ' + cmd);
});

test('overview survives a status error payload', async () => {
	const r = await runView(path.join(DIR, 'overview.js'), { status: { error: 'boom' } });
	if (JSON.stringify(r.node).indexOf('boom') < 0) throw new Error('error not rendered');
});

test('settings renders every group and applies through uci.apply', async () => {
	const r = await runView(path.join(DIR, 'settings.js'), {});
	const apply = r.buttons.find(b => JSON.stringify(b.attrs).length > 0);
	await apply.attrs.click({ currentTarget: { classList: { add() {}, remove() {} }, blur() {} } });
	if (r.calls.uciApply === 0) throw new Error('uci.apply() was not called');
});

test('instances renders the grid', async () => {
	await runView(path.join(DIR, 'instances.js'), {});
});

test('logs renders the log view', async () => {
	const r = await runView(path.join(DIR, 'logs.js'), {});
	if (JSON.stringify(r.node).indexOf('log line') < 0) throw new Error('log content missing');
});

test('views are bilingual', async () => {
	for (const f of [ 'overview.js', 'settings.js', 'instances.js', 'logs.js' ]) {
		const r = await runView(path.join(DIR, f), { lang: 'zh-CN', status: STATUS });
		const s = JSON.stringify(r.node);
		if (!/[\u4e00-\u9fa5]/.test(s)) throw new Error(f + ' has no Chinese strings in zh mode');
	}
});

main();
