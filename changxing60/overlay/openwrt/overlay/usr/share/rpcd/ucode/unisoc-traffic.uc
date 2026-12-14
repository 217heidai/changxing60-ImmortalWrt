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
	let dev = c.get('unisoc_modem', 'main', 'data_device') || 'sipa_eth0';
	// No fallback list: usb0 is the LAN gadget here, and booking its (or
	// any other device's) counters as WAN traffic corrupts the ledger.
	// Device absent -> null, and the round does not sample at all.
	return fs.stat('/sys/class/net/' + dev) ? dev : null;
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

// Atomic replace: a crash or power cut mid-write must not leave a torn
// JSON behind -- read_json would return null and the ledger (with the
// data-limit enforcement reading it) would restart from zero. The tmp
// name is unique per write: a fixed '<path>.tmp' lets two writers (the
// lock holder and a round that stole its stale lock) interleave into
// one tmp file and rename a torn mix over the ledger.
function write_atomic(path, data) {
	// mkdtemp is the only creator of the name, so two writers in the same
	// second (the lock holder and a round that stole its stale lock) can
	// never share a tmp file -- time+sequence collided across processes.
	let dir = fs.mkdtemp(fs.dirname(path) + '/.unisoc-traffic-XXXXXX');
	if (dir == null)
		return false;
	let tmp = dir + '/state';
	let f = fs.open(tmp, 'w');
	// a short write (full flash) is a torn ledger, not a save
	if (f == null || f.write(data) != length(data)) {
		if (f) f.close();
		fs.unlink(tmp);
		fs.rmdir(dir);
		return false;
	}
	// Flush to flash before the rename, or a power cut can rename a name
	// whose contents never landed (torn/empty ledger after reboot).
	if (f.sync) f.sync(); else if (f.flush) f.flush();
	f.close();
	if (!fs.rename(tmp, path)) {
		fs.unlink(tmp);
		fs.rmdir(dir);
		return false;
	}
	fs.rmdir(dir);
	return true;
}

function save_state(st, force) {
	// Stolen-lock guard: a round that ran past the 10 s stale limit may
	// have lost the lock to a newer round; saving now would overwrite
	// its ledger with this round's older one. Recheck the token before
	// each write, not just at release.
	if (!lock_mine())
		return;
	write_atomic(RUN_STATE, sprintf('%J', st));
	let etc = fs.stat(ETC_STATE);
	if (force || !etc || time() - etc.mtime >= 600) {
		fs.mkdir('/etc/unisoc-modem', 0o755);
		fs.mkdir('/etc/unisoc-modem/traffic', 0o755);
		if (lock_mine())
			write_atomic(ETC_STATE, sprintf('%J', st));
	}
}

// One sampler at a time: the console daemon polls every minute and a user
// opening the console polls too; two concurrent load->sample->save rounds
// would drop the loser's delta. mkdir is the atomic test-and-set; a lock
// older than 10 s is a crashed holder and is stolen.
const LOCKDIR = '/run/unisoc-traffic.lockdir';
let lock_token = null;
function unique_token() {
	let d = fs.mkdtemp('/run/.unisoc-traffic-tok-XXXXXX');
	if (d == null) {
		// pid+time, not time alone: two rounds in the same second
		// (the holder and the round that stole its stale lock) got
		// the same token, and the old holder then still read the
		// lock as its own -- saving over, and releasing, the thief's.
		let stat = fs.readfile('/proc/self/stat');
		let pid = stat ? split(trim(stat), ' ')[0] : '0';
		return sprintf('%s-%d', pid, time());
	}
	fs.rmdir(d);
	return d;
}
function lock_mine() {
	return lock_token != null && fs.readfile(LOCKDIR + '/token') == lock_token;
}
function lock_acquire() {
	for (let i = 0; i < 50; i++) {
		if (fs.mkdir(LOCKDIR, 0o755)) {
			// Owner token: a holder whose lock was stolen as stale must
			// not release the thief's lock on its way out.
			lock_token = unique_token();
			// A token that did not land is no lock at all: lock_mine()
			// would read false for ever (nothing ever saved) and
			// lock_release() would leave the lockdir behind to go
			// stale. Give the lock up and answer unsaved instead.
			if (fs.writefile(LOCKDIR + '/token', lock_token) == null) {
				lock_token = null;
				fs.rmdir(LOCKDIR);
				return false;
			}
			return true;
		}
		let st = fs.stat(LOCKDIR);
		if (st && time() - st.mtime > 10) {
			fs.unlink(LOCKDIR + '/token');
			fs.rmdir(LOCKDIR);
			continue;
		}
		// brief spin: a sample round is a few file reads, milliseconds
		for (let j = 0; j < 20000; j++) {}
	}
	return false;
}
function lock_release() {
	if (lock_token == null || fs.readfile(LOCKDIR + '/token') != lock_token)
		return;
	fs.unlink(LOCKDIR + '/token');
	fs.rmdir(LOCKDIR);
	lock_token = null;
}

function sample() {
	// If the lock cannot be had the round still answers, but it must not
	// save: an unlocked load->sample->save racing the holder's round
	// overwrites the holder's newer ledger with a stale one (the atomic
	// write keeps the file whole, it does not keep it current). The
	// delta is not lost -- st.last stays where the holder left it, so
	// the next locked round counts these bytes.
	let locked = lock_acquire();
	let reply = sample_locked(locked);
	if (locked)
		lock_release();
	return reply;
}

function sample_locked(may_save) {
	let st = load_state();
	let dev = wan_device();
	let cur = dev ? counters(dev) : null;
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
		if (may_save)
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
