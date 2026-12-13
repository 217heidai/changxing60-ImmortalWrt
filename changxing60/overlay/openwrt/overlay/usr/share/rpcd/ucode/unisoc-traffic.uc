// unisoc.traffic ubus object for the ufi-tools console: its platform.uc
// reads traffic through ubus unisoc.traffic get {slot} and falls back to
// the ledger at /etc/unisoc-modem/traffic/state.json. Neither existed here
// (mu300 keeps the count in mu300-traffic, which this build does not ship),
// so this object is the ledger: it samples the WAN device counters on each
// get, accumulates per-day/per-month deltas, and keeps the state in /run,
// syncing it to /etc at most every ten minutes (the console daemon polls
// once a minute for its data limit; /etc is flash).
//
// Reply shape is the one platform.uc read_traffic_data returns from the
// ledger fallback: { config, status, days: [{date,rx,tx}], months: [...] },
// newest first. Single SIM: slot is accepted and ignored.

'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';

const RUN_STATE = '/run/unisoc-traffic.json';
const ETC_STATE = '/etc/unisoc-modem/traffic/state.json';

function read_json(path) {
	let raw = fs.readfile(path);
	if (raw == null || raw == '')
		return null;
	try { return json(raw); } catch (e) { return null; }
}

function wan_device() {
	let c = cursor();
	let dev = c.get('unisoc_modem', 'main', 'data_device') || '';
	if (dev != '' && fs.stat('/sys/class/net/' + dev))
		return dev;
	for (let d in ['sipa_eth0', 'usb0', 'wwan0', 'rmnet0'])
		if (fs.stat('/sys/class/net/' + d))
			return d;
	return dev || 'sipa_eth0';
}

function counters(dev) {
	let rx = fs.readfile('/sys/class/net/' + dev + '/statistics/rx_bytes');
	let tx = fs.readfile('/sys/class/net/' + dev + '/statistics/tx_bytes');
	if (rx == null || tx == null)
		return null;
	return { rx: int(trim(rx)), tx: int(trim(tx)) };
}

function load_state() {
	let st = read_json(RUN_STATE) || read_json(ETC_STATE);
	if (!st || type(st) != 'object')
		st = {};
	st.days = st.days || {};
	st.months = st.months || {};
	st.config = st.config || {};
	return st;
}

function save_state(st, force) {
	fs.writefile(RUN_STATE, sprintf('%J', st));
	let etc = fs.stat(ETC_STATE);
	if (force || !etc || time() - etc.mtime >= 600) {
		fs.mkdir('/etc/unisoc-modem', 0o755);
		fs.mkdir('/etc/unisoc-modem/traffic', 0o755);
		fs.writefile(ETC_STATE, sprintf('%J', st));
	}
}

function sample() {
	let st = load_state();
	let dev = wan_device();
	let cur = counters(dev);
	let now = localtime(time());
	let day = sprintf('%04d-%02d-%02d', now.year, now.mon, now.mday);
	let mon = sprintf('%04d-%02d', now.year, now.mon);
	if (cur) {
		let last = st.last || {};
		// A counter that went backwards is a device reset/re-dial: the
		// bytes since the reset are the counter itself, never negative.
		let drx = (last.dev == dev && cur.rx >= (last.rx || 0)) ? cur.rx - (last.rx || 0) : (last.dev == dev ? cur.rx : 0);
		let dtx = (last.dev == dev && cur.tx >= (last.tx || 0)) ? cur.tx - (last.tx || 0) : (last.dev == dev ? cur.tx : 0);
		if (drx > 0 || dtx > 0) {
			st.days[day] = st.days[day] || { rx: 0, tx: 0 };
			st.days[day].rx += drx;
			st.days[day].tx += dtx;
			st.months[mon] = st.months[mon] || { rx: 0, tx: 0 };
			st.months[mon].rx += drx;
			st.months[mon].tx += dtx;
		}
		st.last = { dev, rx: cur.rx, tx: cur.tx };
		save_state(st, false);
	}
	let days = [], months = [];
	for (let k in reverse(sort(keys(st.days))))
		push(days, { date: k, rx: st.days[k].rx || 0, tx: st.days[k].tx || 0 });
	for (let k in reverse(sort(keys(st.months))))
		push(months, { date: k, rx: st.months[k].rx || 0, tx: st.months[k].tx || 0 });
	return {
		config: st.config,
		status: { device: dev, rx: cur ? cur.rx : null, tx: cur ? cur.tx : null },
		days, months
	};
}

const methods = {
	get: {
		args: { slot: 0 },
		call: function(req) { return sample(); }
	}
};

return { 'unisoc.traffic': methods };
