// Tracer grace period in trace_leak_fix, against the game's own
// radiant/js/radiant/object.js with a fake clock, fake $.ajax replies and
// engine progress events delivered through object.js's own handlers.
// usage: node grace_test.js <object.js> <trace_leak_fix.js>
'use strict';
const fs = require('fs');
const vm = require('vm');
const [objectJs, fixJs] = process.argv.slice(2);

function Deferred() {
  let state = 'pending', pmem = null, fmem = null, dmem = null;
  const pcb = [], fcb = [], dcb = [];
  const d = {
    notify(...a) { if (state !== 'pending') return d; pmem = a; pcb.slice().forEach(cb => cb(...a)); return d; },
    progress(cb) { pcb.push(cb); if (pmem) cb(...pmem); return d; },
    reject(...a) { if (state !== 'pending') return d; state = 'rejected'; fmem = a; fcb.slice().forEach(cb => cb(...a)); return d; },
    fail(cb) { fcb.push(cb); if (fmem) cb(...fmem); return d; },
    resolve(...a) { if (state !== 'pending') return d; state = 'resolved'; dmem = a; dcb.slice().forEach(cb => cb(...a)); return d; },
    done(cb) { dcb.push(cb); if (dmem) cb(...dmem); return d; },
    always(cb) { d.done(cb); d.fail(cb); return d; },
  };
  return d;
}

function world(withFix) {
  let now = 0, nextCallId = 100;
  const timers = [];
  const installs = [], removes = [];
  const pendingInstalls = [];
  const handlers = {};
  const ctx = { console: { log() {} }, JSON, Object, Array, Math, String, Number };
  ctx.Date = { now: () => now };
  ctx.setTimeout = (fn, ms) => { timers.push({ at: now + (ms || 0), fn }); return timers.length; };
  ctx.clearTimeout = () => {};
  ctx.window = ctx; ctx.top = {}; ctx.document = {};
  ctx.SimpleClass = { extend(proto) { function C(...a) { if (this.init) this.init(...a); } C.prototype = proto; return C; } };
  ctx._ = { each(o, fn) { if (Array.isArray(o)) o.slice().forEach((v, i) => fn(v, i)); else Object.keys(o || {}).forEach(k => fn(o[k], k)); } };
  const $ = (x) => ({ on(name, fn) { handlers[name] = fn; }, trigger() {}, ready(fn) { fn(); } });
  $.Deferred = Deferred;
  $.isEmptyObject = (o) => Object.keys(o).length === 0;
  $.each = (o, fn) => Object.keys(o || {}).forEach(k => fn(k, o[k]));
  $.ajax = (opts) => {
    const d = Deferred();
    const url = opts.url || '';
    if (url.includes('radiant:install_traces')) {
      const keys = JSON.parse(opts.data);
      installs.push(...keys);
      pendingInstalls.push({ keys, d });
    } else if (url.includes('radiant:remove_trace')) {
      removes.push(JSON.parse(opts.data));
      d.resolve({});
    }
    return d;
  };
  ctx.$ = ctx.jQuery = $;
  ctx.radiant = { assert(c, m) { if (!c) throw new Error(m); } };
  vm.createContext(ctx);
  vm.runInContext(fs.readFileSync(objectJs, 'utf8').replace(/^﻿/, ''), ctx, { filename: 'object.js' });
  ctx.RadiantTrace = undefined;   // only the Tracer part of the fix file applies here
  if (withFix) vm.runInContext(fs.readFileSync(fixJs, 'utf8').replace(/^﻿/, ''), ctx, { filename: 'trace_leak_fix.js' });
  const ids = {};
  const W = {
    radiant: ctx.radiant, installs, removes, ids,
    run(ms) {   // advance the clock, running due timers in order
      const end = now + ms;
      for (;;) {
        timers.sort((a, b) => a.at - b.at);
        if (!timers.length || timers[0].at > end) break;
        const t = timers.shift(); now = Math.max(now, t.at); t.fn();
      }
      now = end;
    },
    reply() {   // the engine answers every pending install batch
      while (pendingInstalls.length) {
        const p = pendingInstalls.shift(); const res = {};
        p.keys.forEach(k => { res[k] = nextCallId; ids[k] = nextCallId; nextCallId++; });
        p.d.resolve(res);
      }
    },
    progress(uri, data) { handlers.radiant_call_progress({ type: 'radiant_call_progress' }, { call_id: ids[uri], data }); },
  };
  return W;
}

let failed = 0;
const check = (cond, msg) => { console.log((cond ? 'ok:   ' : 'FAIL: ') + msg); if (!cond) failed++; };

// 1. a view re-traces the same object every 6.4 s, as the mood datastores did in game
for (const withFix of [false, true]) {
  const W = world(withFix);
  for (let cycle = 0; cycle < 10; cycle++) {
    const t = W.radiant.trace('object://game/16334073');
    W.run(0); W.reply();
    W.run(6400);
    t.destroy();
  }
  W.run(0);
  check(withFix ? (W.installs.length === 1 && W.removes.length === 0) : (W.installs.length === 10 && W.removes.length === 10),
        `re-trace every 6.4 s x10, ${withFix ? 'with fix' : 'vanilla '}: ${W.installs.length} installs, ${W.removes.length} removes`);
}

// 2. an object nobody traces again is removed after the grace period, with its call id
for (const withFix of [false, true]) {
  const W = world(withFix);
  const t = W.radiant.trace('object://game/5');
  W.run(0); W.reply();
  t.destroy();
  const removedAtOnce = W.removes.length;
  W.run(29000);
  const before = W.removes.length;
  W.run(2000);
  const ok = withFix ? (removedAtOnce === 0 && before === 0 && JSON.stringify(W.removes) === JSON.stringify([['object://game/5', 100]]))
                     : JSON.stringify(W.removes) === JSON.stringify([['object://game/5', 100]]);
  check(ok && !W.radiant._tracerMap['object://game/5'],
        `abandoned, ${withFix ? 'with fix' : 'vanilla '}: removes ${JSON.stringify(W.removes)} (at once ${removedAtOnce}, by 29 s ${before}), tracer gone ${!W.radiant._tracerMap['object://game/5']}`);
}

// 3. a trace that joins an idle tracer gets the latest state the engine sent meanwhile
{
  const W = world(true);
  const a = W.radiant.trace('object://game/7');
  W.run(0); W.reply();
  W.progress('object://game/7', { mood: 1 });
  a.destroy();
  W.progress('object://game/7', { mood: 2 });   // arrives while nobody listens
  const seen = [];
  W.radiant.trace('object://game/7').progress(d => seen.push(d.mood));
  W.run(0);
  W.progress('object://game/7', { mood: 3 });
  check(JSON.stringify(seen) === '[2,3]' && W.installs.length === 1,
        `rejoin idle tracer: new trace saw ${JSON.stringify(seen)}, installs ${W.installs.length}`);
}

// 4. two views sharing a tracer: one leaves, nothing is removed or reinstalled
for (const withFix of [false, true]) {
  const W = world(withFix);
  const a = W.radiant.trace('object://game/9');
  const b = W.radiant.trace('object://game/9');
  W.run(0); W.reply();
  a.destroy();
  W.run(60000);
  check(W.removes.length === 0 && W.installs.length === 1 && !!W.radiant._tracerMap['object://game/9'],
        `shared, ${withFix ? 'with fix' : 'vanilla '}: removes ${W.removes.length}, installs ${W.installs.length}`);
}

// 5. dropped before the install reply: no remove until the id is known and the grace period is over
{
  const W = world(true);
  const t = W.radiant.trace('object://game/11');
  W.run(0);
  t.destroy();
  W.reply();
  W.run(5000);
  const early = W.removes.length;
  W.run(30000);
  check(early === 0 && JSON.stringify(W.removes) === JSON.stringify([['object://game/11', 100]]),
        `dropped before reply: removes after 5 s ${early}, after 35 s ${JSON.stringify(W.removes)}`);
}

console.log(failed ? `FAILED ${failed}` : 'PASS');
process.exit(failed ? 1 : 0);
