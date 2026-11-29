'use strict';
// Minimal LuCI runtime mock: evaluates the real view sources and drives
// load()/render() so that API mistakes (missing globals, wrong signatures)
// fail here instead of in a browser.
const fs = require('fs');
const path = require('path');

function format(str, ...args) {
	let i = 0;
	return String(str).replace(/%[sdifoO]/g, () => String(args[i++]));
}
function E(tag, attrs, children) {
	if (arguments.length === 2) { children = attrs; attrs = {}; }
	return { tag: tag, attrs: attrs || {}, children: children == null ? [] : (Array.isArray(children) ? children : [children]) };
}

function collect(node, pred, out) {
	out = out || [];
	if (!node) return out;
	if (Array.isArray(node)) { node.forEach(n => collect(n, pred, out)); return out; }
	if (typeof node !== 'object') return out;
	if (pred(node)) out.push(node);
	(node.children || []).forEach(c => collect(c, pred, out));
	return out;
}

function makeSection() {
	const section = {
		options: [],
		option: function () { const o = makeOption(); section.options.push(o); return o; },
		tab: function () { return section; },
		taboption: function () { return makeOption(); }
	};
	return section;
}

function makeOption() {
	const o = {
		values: [],
		value: function (v, t) { o.values.push(v); return o; },
		depends: function () { return o; },
		default: '',
		datatype: '',
		description: '',
		rmempty: false
	};
	return o;
}

function makeMap() {
	const map = {
		sections: [],
		section: function () { const s = makeSection(); map.sections.push(s); return s; },
		render: function () { return Promise.resolve(E('div', { 'class': 'cbi-map' }, map.sections.map(() => E('div')))); },
		save: function () { return Promise.resolve(); },
		reset: function () { return Promise.resolve(); }
	};
	return map;
}

function createContext(opts) {
	const calls = { exec: [], notifications: [], polls: [], uciApply: 0 };
	const pollModule = { add: function (fn, iv) { calls.polls.push({ fn, iv }); } };
	const status = opts.status || {};

	const modules = {
		view: { extend: function (o) { return o; } },
		form: {
			Map: function () { return makeMap(); },
			NamedSection: function () {},
			TypedSection: function () {},
			GridSection: function () {},
			Value: function () {},
			Flag: function () {},
			ListValue: function () {},
			DynamicList: function () {}
		},
		fs: {
			exec: function (cmd, args) {
				calls.exec.push([ cmd, args ]);
				if (cmd.indexOf('status.sh') >= 0)
					return Promise.resolve({ code: 0, stdout: JSON.stringify(status), stderr: '' });
				return Promise.resolve({ code: 0, stdout: 'log line\n', stderr: '' });
			},
			read: function () { return Promise.resolve(''); }
		},
		uci: {
			load: function () { return Promise.resolve(); },
			apply: function () { calls.uciApply++; return Promise.resolve(0); },
			get: function () { return null; }
		},
		poll: pollModule,
		ui: {
			addNotification: function (t, c, cls) { calls.notifications.push(cls); },
			createHandlerFn: function (ctx, fn) { return typeof fn === 'function' ? fn.bind(ctx) : ctx[fn].bind(ctx); },
			showModal: function () {},
			hideModal: function () {}
		}
	};

	// Only inject host helpers. Do NOT inject host intrinsics such as String:
	// that would shadow the context's own prototype and break helpers like
	// String.prototype.format that are installed inside the sandbox.
	const sandbox = {
		console,
		Promise,
		setTimeout,
		clearTimeout,
		document: { documentElement: { getAttribute: function () { return opts.lang || 'en'; } } },
		navigator: { language: opts.lang || 'en' },
		L: {
			env: { lang: opts.lang || 'en' },
			bind: function (fn, ctx) { return fn.bind(ctx); }
		},
		E: E,
		_: function (s) { return s; },
		require: function (name) {
			if (!(name in modules)) throw new Error('unknown module: ' + name);
			return modules[name];
		}
	};

	return { sandbox, calls };
}

function loadView(file, opts) {
	const src = fs.readFileSync(file, 'utf8');
	// LuCI rewrites the 'require x'; directives into variable bindings.
	const rewritten = src.replace(/^'require ([a-z._]+)';$/gm, 'var $1 = require("$1");');
	const ctx = createContext(opts);
	const vm = require('vm');
	ctx.sandbox.__format = format;
	const context = vm.createContext(ctx.sandbox);
	// LuCI extends String.prototype with format(); each vm context has its own
	// intrinsics, so the helper has to be installed inside the sandbox.
	vm.runInContext('String.prototype.format = function () { var a = [this].concat(Array.prototype.slice.call(arguments)); return __format.apply(null, a); };', context);
	const wrapped = '(function () {\n' + rewritten + '\n})';
	const mod = vm.runInContext(wrapped, context, { filename: file })();
	return { mod, calls: ctx.calls };
}

async function runView(file, opts) {
	const { mod, calls } = loadView(file, opts);
	if (!mod || typeof mod.render !== 'function')
		throw new Error('view does not export render()');
	let loaded;
	if (typeof mod.load === 'function')
		loaded = await mod.load();
	const node = await mod.render(loaded);
	if (!node) throw new Error('render() returned nothing');
	const buttons = collect(node, n => n.attrs && typeof n.attrs.click === 'function');
	return { mod, calls, buttons, node };
}

module.exports = { runView, collect };
