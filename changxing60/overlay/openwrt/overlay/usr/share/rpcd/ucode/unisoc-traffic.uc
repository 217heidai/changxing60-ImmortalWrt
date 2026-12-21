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

// Shape validation: a torn/hand-edited state with days as an array or
// rx as a string used to poison every later round (NaN deltas, crashes
// in sort/keys). Keep only well-formed entries.
function valid_bucket(b) {
	return type(b) == 'object' && type(b.rx) == 'int' && type(b.tx) == 'int' &&
	       b.rx >= 0 && b.tx >= 0;
}
let etc_mtime_seen = null;
function load_state() {
	let run = read_json(RUN_STATE), etc = read_json(ETC_STATE);
	// An /etc ledger newer than the /run copy is an external edit or
	// reset (console/user): it wins, or the next sync overwrote the
	// reset with the stale /run state. Normally /run is newer (it is
	// written every round, /etc every 600 s).
	let rs = fs.stat(RUN_STATE), es = fs.stat(ETC_STATE);
	etc_mtime_seen = es ? es.mtime : 0;
	let st = (etc && es && (!rs || es.mtime > rs.mtime)) ? etc : (run || etc);
	if (!st || type(st) != 'object' || type(st) == 'array')
		st = {};
	let days = {}, months = {};
	if (type(st.days) == 'object')
		for (let k in st.days)
			if (match(k, /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/) && valid_bucket(st.days[k]))
				days[k] = { rx: st.days[k].rx, tx: st.days[k].tx };
	if (type(st.months) == 'object')
		for (let k in st.months)
			if (match(k, /^[0-9]{4}-[0-9]{2}$/) && valid_bucket(st.months[k]))
				months[k] = { rx: st.months[k].rx, tx: st.months[k].tx };
	st.days = days;
	st.months = months;
	if (type(st.config) != 'object' || type(st.config) == 'array')
		st.config = {};
	// Config is written by the console into the /etc ledger, never via
	// this object: re-read it from /etc every round. Taking it from the
	// /run copy shadowed every console edit until the next 600 s sync,
	// which then overwrote the edit with the stale /run config.
	if (etc && type(etc.config) == 'object' && type(etc.config) != 'array')
		st.config = etc.config;
	if (type(st.last) != 'object' || type(st.last.dev) != 'string' ||
	    type(st.last.rx) != 'int' || type(st.last.tx) != 'int' ||
	    st.last.rx < 0 || st.last.tx < 0)
		delete st.last;
	return st;
}

function uptime_s() {
	let raw = fs.readfile('/proc/uptime');
	return raw ? int(split(trim(raw), ' ')[0]) : 0;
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
	// Plain writefile+rename, no fsync: /run is tmpfs and the /etc copy
	// is re-synced from it, so a power cut loses at most one round.
	let dir = fs.mkdtemp ? fs.mkdtemp(fs.dirname(path) + '/.unisoc-traffic-XXXXXX') : null;
	let tmp = dir ? dir + '/state' : path + '.tmp';
	// a short write (full flash) is a torn ledger, not a save
	if (fs.writefile(tmp, data) != length(data)) {
		fs.unlink(tmp);
		if (dir) fs.rmdir(dir);
		return false;
	}
	if (!fs.rename(tmp, path)) {
		fs.unlink(tmp);
		if (dir) fs.rmdir(dir);
		return false;
	}
	if (dir) fs.rmdir(dir);
	return true;
}

// One sampler at a time: the console daemon polls every minute and a user
// opening the console polls too; two concurrent load->sample->save rounds
// would drop the loser's delta. mkdir is the atomic test-and-set; a lock
// older than 10 s is a crashed holder and is stolen.
const LOCKDIR = '/run/unisoc-traffic.lockdir';
let lock_token = null;
function unique_token() {
	let d = fs.mkdtemp ? fs.mkdtemp('/run/.unisoc-traffic-tok-XXXXXX') : null;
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

function save_state(st, force) {
	// Stolen-lock guard: a round that ran past the 10 s stale limit may
	// have lost the lock to a newer round; saving now would overwrite
	// its ledger with this round's older one. Recheck the token before
	// each write, not just at release.
	if (!lock_mine())
		return;
	// External reset/edit of the /etc ledger during this round: saving
	// would overwrite it with the pre-reset state. Skip; next round
	// loads the reset (its mtime wins in load_state).
	let es0 = fs.stat(ETC_STATE);
	if ((es0 ? es0.mtime : 0) != etc_mtime_seen)
		return;
	write_atomic(RUN_STATE, sprintf('%J', st));
	let etc = fs.stat(ETC_STATE);
	// A future mtime (clock stepped back) made time()-mtime negative
	// for ever: the /etc sync never ran again.
	if (force || !etc || etc.mtime > time() + 60 || time() - etc.mtime >= 600) {
		fs.mkdir('/etc/unisoc-modem', 0o755);
		fs.mkdir('/etc/unisoc-modem/traffic', 0o755);
		if (lock_mine() && write_atomic(ETC_STATE, sprintf('%J', st))) {
			let es1 = fs.stat(ETC_STATE);
			etc_mtime_seen = es1 ? es1.mtime : etc_mtime_seen;
		}
	}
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
				fs.unlink(LOCKDIR + '/token');
				fs.rmdir(LOCKDIR);
				return false;
			}
			// Uptime stamp for staleness: wall-clock mtime jumps with
			// NTP, which made a fresh lock look stale (or immortal).
			// A stamp that did not land leaves staleness to that same
			// wall clock, so give the lock up like a failed token.
			if (fs.writefile(LOCKDIR + '/since', sprintf('%d', uptime_s())) == null) {
				lock_token = null;
				fs.unlink(LOCKDIR + '/since');
				fs.unlink(LOCKDIR + '/token');
				fs.rmdir(LOCKDIR);
				return false;
			}
			return true;
		}
		let seen_token = fs.readfile(LOCKDIR + '/token');
		let since = fs.readfile(LOCKDIR + '/since');
		// Token/since must describe the same holder: a release+acquire
		// between the reads paired a fresh token with a stale stamp
		// and the fresh lock was stolen as stale.
		if (fs.readfile(LOCKDIR + '/token') != seen_token)
			continue;
		let stale = false;
		if (since != null && match(trim(since), /^[0-9]+$/))
			stale = uptime_s() - int(trim(since)) > 10;
		else {
			let st = fs.stat(LOCKDIR);
			stale = st && time() - st.mtime > 10 && st.mtime <= time();
		}
		if (stale) {
			// Steal by rename, not unlink-in-place: between the stale
			// check and an unlink, the holder can release and a fresh
			// holder acquire, and unlinking then deletes the fresh
			// lock. Rename is atomic (one stealer wins); verify the
			// moved lock is the stale one observed, else put it back.
			let trash = fs.mkdtemp('/run/.unisoc-traffic-stale-XXXXXX');
			if (trash == null)
				continue;
			fs.rmdir(trash);
			if (!fs.rename(LOCKDIR, trash))
				continue;
			if (fs.readfile(trash + '/token') != seen_token ||
			    fs.readfile(trash + '/since') != since) {
				// Not the stale lock observed: put it back. If
				// the rename back fails a fresh lock already
				// sits at LOCKDIR -- deleting trash then
				// destroyed the moved holder's lock record;
				// leave it (in /run, bounded, rare) instead.
				fs.rename(trash, LOCKDIR);
				continue;
			}
			fs.unlink(trash + '/since');
			fs.unlink(trash + '/token');
			fs.rmdir(trash);
			continue;
		}
		// brief spin: a sample round is a few file reads, milliseconds
		for (let j = 0; j < 20000; j++) {}
	}
	return false;
}
function lock_release() {
	if (!lock_mine())
		return;
	let mine = lock_token;
	lock_token = null;
	// Rename out first, then verify: unlink-in-place after the
	// lock_mine() check could delete a thief's fresh lock files if
	// the steal landed between check and unlink.
	let trash = fs.mkdtemp('/run/.unisoc-traffic-rel-XXXXXX');
	if (trash == null)
		return;
	fs.rmdir(trash);
	if (!fs.rename(LOCKDIR, trash))
		return;
	if (fs.readfile(trash + '/token') != mine) {
		// Someone else's lock: rename back, and on failure leave
		// trash alone rather than deleting their lock record.
		fs.rename(trash, LOCKDIR);
		return;
	}
	fs.unlink(trash + '/since');
	fs.unlink(trash + '/token');
	fs.rmdir(trash);
}

let cache_reply = null, cache_at = 0;
function sample_locked(may_save) {
	let st = load_state();
	let dev = wan_device();
	let cur = dev ? counters(dev) : null;
	let now = localtime(time());
	let day = sprintf('%04d-%02d-%02d', now.year, now.mon, now.mday);
	let mon = sprintf('%04d-%02d', now.year, now.mon);
	// Pre-NTP clock (1970): answer with what is stored, record nothing --
	// booking deltas under 1970 dates corrupts the ledger for good. The
	// delta is not lost: st.last stays put, so the first post-NTP round
	// counts those bytes under the right day.
	let clock_ok = now.year >= 2020;
	// A clock stepped far into the future booked under future dates
	// and the 400-day prune then deleted all real history. A jump of
	// more than the prune horizon since the last save is a clock
	// fault, not 400 idle days: record nothing this round.
	if (clock_ok && type(st.saved) == 'int' && st.saved > 0 &&
	    time() - st.saved > 400 * 86400) {
		clock_ok = false;
		// Rebase saved, or every later round re-detects the same jump
		// and the ledger never records again. This round still books
		// nothing and does not prune; the next round is judged
		// against the new clock. Advance last too, so the jump
		// interval's bytes are not booked under the new date.
		st.saved = time();
		if (cur)
			st.last = { dev, rx: cur.rx, tx: cur.tx };
		if (may_save)
			save_state(st, false);
	}
	if (cur && clock_ok) {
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
		// Keep 400 days of daily buckets (months: the same horizon).
		let cutoff = localtime(time() - 400 * 86400);
		let cut_day = sprintf('%04d-%02d-%02d', cutoff.year, cutoff.mon, cutoff.mday);
		let cut_mon = sprintf('%04d-%02d', cutoff.year, cutoff.mon);
		for (let k in st.days)
			if (k < cut_day) delete st.days[k];
		for (let k in st.months)
			if (k < cut_mon) delete st.months[k];
		st.saved = time();
		if (may_save)
			save_state(st, false);
	}
	// Newest first.
	let days = [], months = [];
	let day_keys = reverse(sort(keys(st.days)));
	for (let i = 0; i < length(day_keys); i++) {
		let k = day_keys[i];
		push(days, { date: k, rx: st.days[k].rx || 0, tx: st.days[k].tx || 0 });
	}
	let mon_keys = reverse(sort(keys(st.months)));
	for (let i = 0; i < length(mon_keys); i++) {
		let k = mon_keys[i];
		push(months, { date: k, rx: st.months[k].rx || 0, tx: st.months[k].tx || 0 });
	}
	return {
		config: st.config,
		status: { device: dev, rx: cur ? cur.rx : null, tx: cur ? cur.tx : null },
		days, months
	};
}

function sample() {
	// Console polls can arrive every second; each round rewrites and
	// fsyncs the ledger in rpcd. Answer from cache for 4 s: deltas are
	// not lost, st.last only advances on a real round.
	if (cache_reply && time() - cache_at < 4)
		return cache_reply;
	// If the lock cannot be had the round still answers, but it must not
	// save: an unlocked load->sample->save racing the holder's round
	// overwrites the holder's newer ledger with a stale one (the atomic
	// write keeps the file whole, it does not keep it current). The
	// delta is not lost -- st.last stays where the holder left it, so
	// the next locked round counts these bytes.
	let locked = lock_acquire();
	let reply;
	try {
		reply = sample_locked(locked);
	} catch (e) {
		// Never leave the lock behind on a throw: the stale lock then
		// blocks every later round for 10 s and hides the real error.
		if (locked)
			lock_release();
		warn('unisoc.traffic sample failed: ' + e + '\n');
		die(e);
	}
	if (locked)
		lock_release();
	cache_reply = reply;
	cache_at = time();
	return reply;
}

const methods = {
	get: {
		args: { slot: 0 },
		call: function(req) { return sample(); }
	}
};

return { 'unisoc.traffic': methods };
