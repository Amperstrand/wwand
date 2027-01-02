// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand — reject-aware RAT back-off: when the network keeps refusing a card's
// 5G registration and the modem answers every refusal by dropping LTE too,
// stop offering 5G for THAT card, and try it again rarely. The policy as data
// lives in DEFAULTS below and in the modem's `rat_backoff_*` options.
//
// Why it is needed (Quectel RG502Q-EA, silent.link eSIM roaming on Telia
// Norway 242/02, 2026-12-30 to 2027-01-01; Amperstrand/conwrt-bench#244): the
// visited network rejected every NR5G registration (5GMM cause 9 "UE identity
// cannot be derived" and 27 "N1 mode not allowed"), and the firmware took LTE
// down with it each time — `connection lost: EMM detached`, a re-attach, `ipv4
// up` 3–13 s later, in bursts 31–96 s apart, 36 rejects in 14 h. LTE itself
// worked every time. Nothing in wwand saw a fault: the recovery ladder counts
// connection attempts and the re-attach succeeded within the hold.
//
// How it decides:
//   - only an NR5G reject with a PERMANENT cause counts (PERMANENT below);
//     congestion, network failure and the like stay with the recovery ladder,
//     which is what they are.
//   - counted per card (ICCID) and PLMN in a sliding window; `rejects` within
//     `window` is the verdict: NR5G out of the modem's mode mask for the card.
//   - while off, one bounded probe: NR5G back on for `probe` seconds, the
//     first `interval` after the verdict, doubling after each failed probe up
//     to `max`, and none at all after `probes` consecutive failures — until an
//     admin reset or a different card.
//
// What it never does, and why each matters:
//   - touch any RAT but NR5G. The mask written is the one the modem runs (or
//     the configured `modes`) minus the NR5G bit, nothing else, so LTE — the
//     RAT that works — is never taken away. A mask that would end up empty is
//     not written at all.
//   - apply itself after registration. The PLMN is not known before the modem
//     registers, so the back-off is in force per CARD: an active record for
//     the card in the slot is applied at bring-up, before the first
//     registration attempt (modem_init_qmi step_confnet_modes), and the PLMNs
//     it was learned on are recorded with it. A record for another network is
//     no reason to lift it here: a lift-then-reject-then-back-off round on
//     every network change costs more holes than it saves; the probe runs
//     wherever the modem is when it is due, and a pass clears the card.
//   - keep a probe alive through trouble. A probe starts only on a registered,
//     READY modem, and ends as FAILED the moment a verdict count arrives, or
//     as ABANDONED (= failed) when the modem re-initialises or loses its
//     registration mid-window: the safe mask goes back at once, and the
//     schedule doubles rather than spinning.
//   - count on the clock. These boxes have no RTC; before NITZ the wall clock
//     is years behind. A probe time in the future stays "not due" then — the
//     safe direction — and a `since` newer than `now` (a clock that went
//     backwards) holds the probe as well.
//
// The record is kept in ONE file (DEFAULT_PATH, written atomically; a few
// writes a day at most) so it survives a reboot and a modem reset, unlike the
// recovery counters in /tmp that the reboot clears on purpose.
//
// fx (injected; the default is netlink.default_fx):
//   read(path)            file contents or null
//   write_atomic(path, s) whole-file replace, true on success
//   mkdir(path)           (optional) creates the state directory
//
// Every function that changes the record persists it; one that finds the file
// unreadable carries on with an empty record and says so once.

'use strict';

import * as nasmod from 'wwand.codec.schema.nas';

export const DEFAULTS = {
	rejects: 3,          // NR5G rejects within `window` that make the verdict
	window: 600,         // s
	probe: 300,          // s with NR5G back on
	interval: 86400,     // s from the verdict to the first probe; doubles per failed probe
	max: 604800,         // s: the doubled interval's ceiling (7 days)
	probes: 3,           // consecutive failed probes until none are scheduled
	lost_grace: 60,      // s a probe tolerates the modem being unregistered
};

// EMM / MM / 5GMM reject causes that say "this subscription or UE is not
// allowed in this mode on this network" (TS 24.301 §9.9.3.9, TS 24.501
// §5.7.1.3; the names are REJECT_CAUSE in codec/schema/nas.uc). Only these
// count: they are not fixed by a retry, a radio cycle or a reset. Everything
// else — 15 no suitable cells, 17 network failure, 22 congestion, the
// tracking-area causes the modem answers by moving — may clear on its own and
// is left alone. 9 and 27 are the two seen on the RG502Q-EA.
export const PERMANENT = {
	'2': 1, '3': 1, '6': 1, '7': 1, '8': 1, '9': 1, '11': 1,
	'14': 1, '25': 1, '26': 1, '27': 1,
};

export const DEFAULT_PATH = '/etc/wwand/rat_backoff.json';

// limits for the policy read from config: a value outside them is not a
// policy anyone wants (a window of years, a probe of days)
const LIMITS = {
	rejects: [ 1, 100 ], window: [ 10, 86400 ], probe: [ 10, 3600 ],
	interval: [ 60, 30 * 86400 ], max: [ 60, 30 * 86400 ], probes: [ 1, 10 ],
};

// policy_of(cfg): the modem's rat_backoff_* options over DEFAULTS, each
// clamped to its LIMITS; an unparsable value keeps the default. Pure.
export function policy_of(cfg)
{
	let out = { ...DEFAULTS };

	for (let k, lim in LIMITS) {
		let v = +(cfg?.['rat_backoff_' + k] ?? '');

		if (!(v > 0))
			continue;

		out[k] = (v < lim[0]) ? lim[0] : (v > lim[1]) ? lim[1] : v;
	}

	return out;
};

// enabled(cfg): `option rat_backoff '0'` switches the whole feature off.
export function enabled(cfg)
{
	let v = cfg?.rat_backoff;

	return !(v != null && (v == false || v == 0 || v == '0' || v == 'off' || v == 'no'));
};

// off_mask(mask): the mask without NR5G, or null when that would leave
// nothing (a modem that allows only NR5G is not one to take it from). Pure.
export function off_mask(mask)
{
	if (mask == null)
		return null;

	let out = mask & ~nasmod.MODE_BITS.nr5g;

	return (out & nasmod.MODE_ALL) ? out : null;
};

// on_mask(configured, live): the mask to restore when the back-off ends: the
// configured one when there is one, else the live one with NR5G back — the
// exact bit that was taken. Pure.
export function on_mask(configured, live)
{
	if (configured != null)
		return configured;

	return (live == null) ? null : (live | nasmod.MODE_BITS.nr5g);
};

// effective_mask(rb, configured, live): the mask the modem should run while
// the back-off is in force (rb.active()), else the configured one — null when
// nothing is configured and the modem keeps its own. Pure.
export function effective_mask(rb, configured, live)
{
	if (!rb?.active())
		return configured ?? null;

	return off_mask(configured ?? live);
};

// plmn_text(plmn): '242/02' from a serving-system PLMN { mcc, mnc, mnc_digits }.
export function plmn_text(plmn)
{
	if (!plmn || plmn.mcc == null || plmn.mnc == null)
		return null;

	return (+plmn.mnc_digits == 3 || +plmn.mnc >= 100)
		? sprintf('%03d/%03d', +plmn.mcc, +plmn.mnc)
		: sprintf('%03d/%02d', +plmn.mcc, +plmn.mnc);
};

// create(opts): the record for one modem object.
//   fx, path, now (wall-clock seconds; `time()`), log(level, msg), policy
// self.select(iccid) names the card in use; everything else is about it.
export function create(opts)
{
	let fx = opts.fx;
	let path = opts.path ?? DEFAULT_PATH;
	let now = opts.now ?? (() => time());
	let log = opts.log ?? ((l, m) => null);
	let policy = { ...DEFAULTS, ...(opts.policy ?? {}) };   // self.policy: a test may retune it

	let self = {
		state: { version: 1, cards: {} },   // the file, as last read or written
		entry: null,                        // the selected card's record (live)
		iccid: null,
		need_apply: false,                  // the verdict landed; the modem still has to be told
		lost_since: null,                   // probe: since when the modem was not registered
		unreadable: false,
		policy: policy,
		now: now,
		fx: fx,
	};

	// the file as a plain object again; anything else is no record
	self.load = function() {
		self.state = { version: 1, cards: {} };

		let raw;

		try {
			raw = fx?.read?.(path);
		} catch (e) {
			raw = null;
		}

		if (raw == null || raw == '')
			return self.state;

		try {
			let d = json(raw);

			if (type(d) == 'object' && type(d.cards) == 'object')
				self.state = { version: 1, cards: { ...(d.cards ?? {}) } };
		} catch (e) {
			self.unreadable = true;
			log('warn', sprintf('RAT back-off: %s is not a record (%s) — starting an empty one', path, e));
		}

		return self.state;
	};

	self.save = function() {
		try {
			// a count in progress is not a record worth a write
			for (let iccid, e in self.state.cards)
				if (e?.state == null)
					delete self.state.cards[iccid];

			let data = sprintf('%J\n', self.state);

			if (fx?.mkdir)
				fx.mkdir(replace(path, /\/[^\/]*$/, ''));

			if (fx?.write_atomic?.(path, data))
				return true;

			if (fx?.write?.(path, data))
				return true;

			log('warn', sprintf('RAT back-off: could not write %s', path));
		} catch (e) {
			log('warn', sprintf('RAT back-off: could not write %s (%s)', path, e));
		}

		return false;
	};

	// select(iccid): the card now in the slot — its record, when it has one.
	// A probe left in the file by a daemon that died mid-window is abandoned
	// here: the bring-up that reads the card starts from the safe mask. null
	// (ICCID not read yet) selects nothing and keeps the file as it is.
	self.select = function(iccid) {
		self.iccid = (iccid != null && iccid != '') ? sprintf('%s', iccid) : null;
		self.entry = null;
		self.lost_since = null;

		if (!self.iccid)
			return null;

		let e = self.state.cards[self.iccid];

		if (e != null && type(e) != 'object') {
			delete self.state.cards[self.iccid];
			e = null;
		}

		if (e && type(e.plmns) != 'object')
			e.plmns = {};

		self.entry = e;

		if (e?.state == 'probing')
			self.probe_end('abandoned');

		return e;
	};

	// the selected card's record, made on first use: one without a state is
	// only a count in progress, not a back-off, and is not kept in the file
	let rec = () => {
		if (!self.iccid)
			return null;

		if (!self.entry) {
			self.entry = { plmns: {} };
			self.state.cards[self.iccid] = self.entry;
		}

		return self.entry;
	};

	// active(): NR5G has to stay off for the selected card.
	self.active = function() {
		return !!(self.entry && (self.entry.state == 'off' || self.entry.state == 'probing'));
	};

	// is_off(): the verdict is in force — a probe is active too, but has
	// nr5g back on for its window; is_probing(): that window is running
	self.is_off = () => self.entry?.state == 'off';
	self.is_probing = () => self.entry?.state == 'probing';

	// plmn: the network a reject is attributed to — the one the indication
	// names, else the one the modem is registered on, else the last one seen
	let plmn_of = (r, reg) => r?.reject_plmn ?? plmn_text(reg?.plmn) ?? self.entry?.last_plmn ?? '000/00';

	// on_reject(r, reg): one NAS network reject (qmi_backend.network_reject
	// shape) as it arrived. Returns null when it does not count, else
	//   { verdict: bool, probe_failed: bool, plmn, cause, count }
	// A verdict switches the card off (or fails a running probe) and persists.
	self.on_reject = function(r, reg) {
		if (!self.iccid || r?.reject_rat != 'NR5G' || !PERMANENT[sprintf('%d', r.reject_cause)])
			return null;

		let e = rec();
		let t = now();
		let plmn = plmn_of(r, reg);
		let p = e.plmns[plmn];

		if (type(p) != 'object')
			p = e.plmns[plmn] = { count: 0, total: 0, causes: {} };

		// a window that has closed starts a new count
		if (p.first_at == null || t < p.first_at || t - p.first_at > self.policy.window) {
			p.count = 0;
			p.first_at = t;
		}

		p.count = (p.count ?? 0) + 1;
		p.last_at = t;
		e.last_plmn = plmn;
		p.total = (p.total ?? 0) + 1;
		p.causes = (type(p.causes) == 'object') ? p.causes : {};
		p.causes[sprintf('%d', r.reject_cause)] = (p.causes[sprintf('%d', r.reject_cause)] ?? 0) + 1;

		let res = { verdict: false, probe_failed: false, plmn: plmn, cause: r.reject_cause, count: p.count };

		if (p.count < self.policy.rejects)
			return res;

		// the verdict is the end of this count: what comes later counts anew
		p.count = 0;
		p.first_at = null;
		res.verdict = true;

		if (e.state == 'probing') {
			res.probe_failed = true;
			self.probe_end('failed');
			return res;
		}

		if (e.state == 'off') {
			// off, and the modem still tried 5G: the write did not take, or
			// the firmware ignores the mask — nothing here can fix that, and
			// saying so once is what status can answer from
			e.mask_refused = (e.mask_refused ?? 0) + 1;
			self.save();
			return res;
		}

		e.state = 'off';
		e.since = t;
		e.failed_probes = 0;
		e.probe_at = t + self.policy.interval;
		e.probe_started = null;
		e.mask_refused = 0;
		e.verdict_at = t;
		e.last_plmn = plmn;
		self.need_apply = true;
		self.save();

		return res;
	};

	// note_cell(serving): the cell the modem was on at the verdict, for the
	// record ("per tower" starts with knowing which).
	self.note_cell = function(serving) {
		if (!self.entry)
			return;

		let pick = (c) => (c?.earfcn != null || c?.pci != null)
			? { earfcn: c.earfcn ?? null, pci: c.pci ?? null } : null;

		self.entry.cell = {
			lte: pick(serving?.lte),
			nr: pick(serving?.nr),
		};
	};

	// schedule(): the next probe after a failed one — the interval, doubled
	// per failure already behind it, capped at max; none once `probes` failed.
	self.schedule = function() {
		let e = self.entry;

		e.failed_probes = (e.failed_probes ?? 0) + 1;
		e.probe_started = null;
		e.state = 'off';

		if (e.failed_probes >= self.policy.probes) {
			e.probe_at = null;
			return null;
		}

		e.probe_at = now() + min(self.policy.interval * (1 << e.failed_probes), self.policy.max);

		return e.probe_at;
	};

	// probe_due(): the probe may start now — the clock says so, and it is not
	// a clock that went backwards since the verdict.
	self.probe_due = function() {
		let e = self.entry;

		if (!e || e.state != 'off' || e.probe_at == null)
			return false;

		let t = now();

		return t >= e.probe_at && t >= (e.since ?? 0);
	};

	// probe_start(): NR5G goes back on for `probe` seconds. Persists.
	self.probe_start = function() {
		let e = self.entry;

		if (!e || e.state != 'off')
			return false;

		e.state = 'probing';
		e.probe_started = now();
		e.probe_at = null;

		// the probe is judged by its own rejects
		for (let plmn, p in e.plmns) {
			p.count = 0;
			p.first_at = null;
		}

		self.lost_since = null;
		self.need_apply = true;
		self.save();

		return true;
	};

	// probe_left(): seconds until the window ends, null when none is running.
	self.probe_left = function() {
		let e = self.entry;

		if (!e || e.state != 'probing' || e.probe_started == null)
			return null;

		return max(0, self.policy.probe - (now() - e.probe_started));
	};

	// probe_tick(registered): the running probe's time and registration
	// supervision. Returns 'passed' | 'abandoned' | null. A pass ends the
	// back-off for the card for good (NR5G stays on); the counter starts from
	// zero, so a return of the rejects is a fresh verdict after `rejects`.
	self.probe_tick = function(registered) {
		let e = self.entry;

		if (!e || e.state != 'probing')
			return null;

		let t = now();

		if (registered) {
			self.lost_since = null;
		} else {
			if (self.lost_since == null)
				self.lost_since = t;

			if (t - self.lost_since >= self.policy.lost_grace) {
				self.probe_end('abandoned');
				return 'abandoned';
			}
		}

		if (t - e.probe_started >= self.policy.probe) {
			self.probe_end('passed');
			return 'passed';
		}

		return null;
	};

	// probe_end(outcome): 'passed' clears the card; 'failed' and 'abandoned'
	// reschedule. Returns the outcome; persists either way.
	self.probe_end = function(outcome) {
		let e = self.entry;

		if (!e || e.state != 'probing')
			return null;

		if (outcome == 'passed') {
			delete self.state.cards[self.iccid];
			self.entry = null;
			self.need_apply = true;
			self.save();
			return outcome;
		}

		self.schedule();
		self.need_apply = true;
		self.save();

		return outcome;
	};

	// reset(): the admin's word (ubus modem_rat_backoff): the card's record
	// goes, NR5G is offered again and the next reject counts from zero.
	// Returns true when there was a record.
	self.reset = function() {
		let had = !!(self.iccid && self.state.cards[self.iccid]);

		if (self.iccid)
			delete self.state.cards[self.iccid];

		self.entry = null;
		self.lost_since = null;
		self.need_apply = true;
		self.save();

		return had;
	};

	// view(): the status shape — what the daemon shows, never more than that.
	self.view = function() {
		let e = self.entry;

		if (!e)
			return null;

		let plmns = {};

		for (let plmn, p in (e.plmns ?? {}))
			plmns[plmn] = { rejects: p.count ?? 0, total: p.total ?? 0, causes: { ...(p.causes ?? {}) },
				window_left: (p.first_at != null) ? max(0, self.policy.window - (now() - p.first_at)) : 0 };

		return {
			state: e.state ?? null,
			since: e.since ?? null,
			probe_at: e.probe_at ?? null,
			probe_in: (e.state == 'off' && e.probe_at != null) ? max(0, e.probe_at - now()) : null,
			exhausted: (e.state == 'off' && e.probe_at == null),
			counting: (e.state == null),
			failed_probes: e.failed_probes ?? 0,
			probing_for: self.probe_left(),
			plmns: plmns,
			last_verdict: (e.verdict_at != null) ? { at: e.verdict_at, plmn: e.last_plmn ?? null } : null,
			cell: e.cell ?? null,
			mask_refused: e.mask_refused ?? 0,
			policy: { ...policy },
		};
	};

	return self;
};
