// wwand tests — the reject-aware RAT back-off (rat_backoff.uc) as a pure
// state machine: counting, verdict, probe schedule, the clock without an RTC,
// persistence. The modem-side wiring (the mask write, the radio cycle, the
// bring-up before registration) is test_modem's "RAT back-off" scenarios.

'use strict';

import { eq, ok, done } from './lib/check.uc';
import * as fakefx from './lib/fakefx.uc';
import * as nasmod from 'wwand/codec/schema/nas.uc';
import * as rat_backoff from 'wwand/rat_backoff.uc';

const PATH = '/state/rat_backoff.json';
const ICCID = '89490200001022832490';
const LTE = nasmod.MODE_BITS.lte, NR = nasmod.MODE_BITS.nr5g;

let t = 1700000000;
let files = {};
let writes = 0;
let logs = [];

let fx = {
	read: (p) => files[p] ?? null,
	write_atomic: (p, d) => { writes++; files[p] = d; return true; },
	mkdir: (p) => true,
};

// the policy under test: small numbers, so the doubling is readable
let policy = { rejects: 3, window: 600, probe: 300, interval: 1000, max: 5000, probes: 3, lost_grace: 60 };

let rb = rat_backoff.create({ fx, path: PATH, now: () => t, log: (l, m) => push(logs, l + ' ' + m), policy });
let rej = { reject_rat: 'NR5G', reject_cause: 9, reject_plmn: '242/02' };
let reject = (over) => rb.on_reject({ ...rej, ...(over ?? {}) }, null);
let saved = () => json(files[PATH] ?? '{}');

rb.load();

// --- the pure helpers -------------------------------------------------------

eq([ rat_backoff.off_mask(LTE | NR), rat_backoff.off_mask(NR), rat_backoff.off_mask(null) ],
	[ LTE, null, null ], 'off_mask: nr5g out, nothing when that is all there is');
eq([ rat_backoff.on_mask(LTE, LTE | NR), rat_backoff.on_mask(null, LTE), rat_backoff.on_mask(null, null) ],
	[ LTE, LTE | NR, null ], 'on_mask: the configured one, else the live one with nr5g back');
eq([ rat_backoff.enabled({}), rat_backoff.enabled({ rat_backoff: '0' }), rat_backoff.enabled({ rat_backoff: false }),
     rat_backoff.enabled({ rat_backoff: '1' }) ], [ true, false, false, true ], 'enabled: on unless switched off');
eq(rat_backoff.policy_of({ rat_backoff_rejects: '5', rat_backoff_window: 'x', rat_backoff_probe: '1',
                           rat_backoff_interval: '999999999', rat_backoff_probes: '' }),
	{ rejects: 5, window: 600, probe: 10, interval: 30 * 86400, max: 604800, probes: 3, lost_grace: 60 },
	'policy_of: configured values over the defaults, clamped, unparsable ones dropped');
eq(rat_backoff.plmn_text({ mcc: 242, mnc: 2 }), '242/02', 'plmn_text: 2-digit MNC');
eq(rat_backoff.plmn_text({ mcc: 310, mnc: 30, mnc_digits: 3 }), '310/030', 'plmn_text: the width is kept');

// --- counting: what counts, and what does not ------------------------------

eq(reject(), null, 'no card selected: nothing is counted');
eq(rb.active(), false, 'no card: nothing in force');
rb.select(ICCID);
eq(rb.view(), null, 'a card without a record has no view yet');
eq(rb.active(), false, 'a card without a record: nothing in force');

eq(reject({ reject_rat: 'LTE' }), null, 'an LTE reject does not count: LTE is the RAT that works');
eq(reject({ reject_cause: 15 }), null, 'a transient cause (15, no suitable cells) does not count');
eq(reject({ reject_cause: 17 }), null, 'a transient cause (17, network failure) does not count');
eq(rb.view(), null, 'nothing counted, no record');
eq(writes, 0, 'nothing persisted yet');

let r1 = reject();
eq(r1, { verdict: false, probe_failed: false, plmn: '242/02', cause: 9, count: 1 }, 'reject 1: counted');
eq(reject().count, 2, 'reject 2: counted');
eq(rb.active(), false, 'two rejects: not yet a verdict');
eq(writes, 0, 'a count in progress is not written to flash');
eq(rb.view().counting, true, '...but status shows the count');
eq(rb.view().plmns['242/02'].rejects, 2, 'status: two in the window');

t += 601;   // the window closed
eq(reject().count, 1, 'a reject after the window counts anew');

eq(reject().count, 2, 'reject: counted');
let v = reject({ reject_cause: 27 });
eq(v.verdict, true, 'reject 3 within the window: the verdict');
eq(rb.active(), true, 'the verdict: nr5g off for the card');
eq(rb.need_apply, true, 'the verdict: the modem has to be told');
eq(writes, 1, 'the verdict is persisted');
eq(saved().cards[ICCID].state, 'off', 'file: state off');
eq(saved().cards[ICCID].plmns['242/02'], { count: 0, total: 5, causes: { '9': 4, '27': 1 }, first_at: null, last_at: t },
	'file: the tallies per PLMN and cause; the window closed by the verdict');
eq(rb.view().probe_at, t + 1000, 'the first probe one interval after the verdict');
eq(rb.view().probe_in, 1000, 'status: when');
eq([ rb.view().exhausted, rb.view().failed_probes, rb.view().mask_refused ], [ false, 0, 0 ], 'status: a fresh record');

// per PLMN: a reject on another network is its own count
eq(reject({ reject_plmn: '242/14' }).count, 1, 'another PLMN counts on its own');
eq(reject({ reject_plmn: '242/14' }).count, 2, 'another PLMN: two');
eq(reject({ reject_plmn: '242/14' }).verdict, true, 'another PLMN reaches its own verdict');
eq([ rb.view().mask_refused, rb.view().failed_probes, rb.view().probe_at ],
	[ 1, 0, t + 1000 ], 'off, and refused again: counted as "the modem did not hold the mask", the schedule unchanged');

// --- effective mask: what validate, autocorrect and init compare against ----
let live = LTE | NR;

eq(rat_backoff.effective_mask(rb, null, live), LTE, 'effective: nothing configured — the live mask without nr5g');
eq(rat_backoff.effective_mask(rb, LTE | nasmod.MODE_BITS.umts | NR, live), LTE | nasmod.MODE_BITS.umts,
	'effective: the configured mask without nr5g');
eq(rat_backoff.effective_mask(rb, NR, live), null, 'effective: configured nr5g-only leaves nothing to run');
eq(rat_backoff.effective_mask(null, LTE | NR, live), LTE | NR, 'effective: no back-off, the configured mask');
eq(rat_backoff.effective_mask(null, null, live), null, 'effective: no back-off, nothing configured — the modem keeps its own');

// --- persistence: a restart keeps the record ------------------------------
rb = rat_backoff.create({ fx, path: PATH, now: () => t, log: () => null, policy });
rb.load();
eq(rb.active(), false, 'reloaded, no card selected: nothing in force');
rb.select(ICCID);
eq([ rb.active(), rb.view().state, rb.view().plmns['242/02'].total, rb.view().plmns['242/14'].total ],
	[ true, 'off', 5, 3 ], 'reloaded: the record is back, both PLMNs');
eq(rb.need_apply, false, 'reloaded: the bring-up applies it at its own step, nothing pending');
eq(rb.view().probe_in, 1000, 'reloaded: the probe time survived');

// --- the probe: due only when the clock says so ----------------------------
eq(rb.probe_due(), false, 'not due before probe_at');
t += 999;
eq(rb.probe_due(), false, 'not due one second early');
t += 1;
eq(rb.probe_due(), true, 'due at probe_at');
eq(rb.probe_start(), true, 'probe starts');
eq([ rb.view().state, rb.view().probing_for, rb.probe_left() ], [ 'probing', 300, 300 ], 'probing: the window runs');
eq(rb.view().plmns['242/02'].rejects, 0, 'probing: the count starts from zero');
eq(rb.need_apply, true, 'probing: nr5g goes back on');
eq(rb.probe_start(), false, 'probing: a second start is refused');
eq(rb.probe_due(), false, 'probing: not due');

t += 299;
eq(rb.probe_tick(true), null, 'probing: the window is not over');
eq(rb.probe_tick(false), null, 'probing: briefly unregistered is tolerated');
t += 1;
eq(rb.probe_tick(true), 'passed', 'probing: the window ended — passed');
eq([ rb.active(), rb.view(), keys(saved().cards) ], [ false, null, [] ], 'passed: the card is cleared, nr5g stays on');
eq(rb.need_apply, true, 'passed: the configured mask is restored (a no-op when nothing is configured)');
eq(reject().count, 1, 'after a pass, the count starts from zero');

// --- a failed probe doubles, three exhaust -----------------------------------
rb.reset();
reject(); reject(); reject();
eq([ rb.view().state, rb.view().failed_probes, rb.view().probe_in ], [ 'off', 0, 1000 ], 'a fresh verdict');

t = rb.view().probe_at;
rb.probe_start();
eq(reject().verdict, false, 'probe: one reject is not a verdict');
eq(reject().count, 2, 'probe: two');
let f = reject();
eq([ f.verdict, f.probe_failed ], [ true, true ], 'probe: the verdict count fails the probe');
eq([ rb.view().state, rb.view().failed_probes, rb.view().probe_in, rb.need_apply ],
	[ 'off', 1, 2000, true ], 'failed: nr5g off again, the interval doubled');
eq(rb.view().exhausted, false, 'failed once: not exhausted');

t = rb.view().probe_at;
rb.probe_start();
eq(rb.probe_tick(false), null, 'probe: unregistered — the grace starts');
t += 60;   // unregistered for lost_grace
eq(rb.probe_tick(false), 'abandoned', 'probe: the modem left the network — abandoned');
eq([ rb.view().state, rb.view().failed_probes, rb.view().probe_in ], [ 'off', 2, 4000 ], 'abandoned counts as failed: doubled again');
eq(rb.probe_due(), false, '...and not due before its time');

t = rb.view().probe_at;
rb.probe_start();
reject(); reject(); reject();
eq([ rb.view().exhausted, rb.view().failed_probes, rb.view().probe_at, rb.probe_due() ],
	[ true, 3, null, false ], 'three failed probes: no probe until an admin reset');

// --- the cap ----------------------------------------------------------------
rb.reset();
rb.policy = { ...policy, probes: 10 };
reject(); reject(); reject();
let intervals = [];

for (let i = 0; i < 5; i++) {
	t = rb.view().probe_at;
	rb.probe_start();
	reject(); reject(); reject();
	push(intervals, rb.view().probe_in);
}

eq(intervals, [ 2000, 4000, 5000, 5000, 5000 ], 'the doubled interval is capped at max');

// --- the reset --------------------------------------------------------------
eq(rb.reset(), true, 'reset: there was a record');
eq([ rb.active(), rb.view(), keys(saved().cards), rb.need_apply ], [ false, null, [], true ],
	'reset: cleared, nr5g back');
eq(rb.reset(), false, 'reset again: nothing to clear');
eq(saved(), { version: 1, cards: {} }, 'file: an empty record');

// --- a probe left behind by a dead daemon is abandoned at bring-up ----------
reject(); reject(); reject();
t = rb.view().probe_at;
rb.probe_start();
rb = rat_backoff.create({ fx, path: PATH, now: () => t, log: (l, m) => push(logs, m), policy });
rb.load();
rb.select(ICCID);
eq([ rb.view().state, rb.view().failed_probes, rb.need_apply ], [ 'off', 1, true ],
	'bring-up mid-probe: abandoned, the safe mask is applied');

// --- no RTC: the clock behind the record is "not due" ----------------------
rb.reset();
t = 1000;   // a boot clock, years behind
reject(); reject(); reject();
eq([ rb.view().since, rb.view().probe_at ], [ 1000, 2000 ], 'a verdict on a boot clock is recorded with it');
eq(rb.probe_due(), false, 'boot clock: probe_at is in the future — not due');
t = 1800000000;
eq(rb.probe_due(), true, 'NITZ set the clock: the real time is past every probe_at — due');

// a record from the future (the clock went backwards): held
rb.reset();
t = 1700000000;
reject(); reject(); reject();
eq([ rb.view().since, rb.view().probe_at ], [ 1700000000, 1700001000 ], 'a verdict at the real time');
t = 1000;
eq(rb.probe_due(), false, 'clock behind since: not due');
t = 1700001000;
eq(rb.probe_due(), true, 'clock back: due');

// --- a PLMN the indication omits is the registered one ---------------------
rb.reset();
eq(rb.on_reject({ reject_rat: 'NR5G', reject_cause: 27 }, { plmn: { mcc: 242, mnc: 14 } }).plmn, '242/14',
	'reject without a PLMN: attributed to the registered network');
eq(reject({ reject_plmn: null }).plmn, '242/14', '...and then to the last one seen');

// --- a damaged file is no record, and is said so once -----------------------
files[PATH] = '{nope';
logs = [];
rb = rat_backoff.create({ fx, path: PATH, now: () => t, log: (l, m) => push(logs, l + ' ' + m), policy });
rb.load();
rb.select(ICCID);
eq([ rb.active(), rb.unreadable, length(logs) ], [ false, true, 1 ], 'a damaged file: an empty record and one warning');

// --- a write that fails is said so, and the in-memory record stands ---------
files[PATH] = null;
rb = rat_backoff.create({ fx: { ...fx, write_atomic: () => false }, path: PATH, now: () => t, log: (l, m) => push(logs, l + ' ' + m), policy });
rb.load();
rb.select(ICCID);
logs = [];
reject(); reject(); reject();
eq([ rb.active(), length(logs) ], [ true, 1 ], 'write failed: the back-off is in force all the same, and the failure is logged');

done('test_rat_backoff');
