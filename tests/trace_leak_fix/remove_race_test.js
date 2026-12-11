// Engine-trace leak when a trace is dropped before its call id arrives.
// Runs the game's own radiant/js/radiant/object.js with a fake $.ajax whose
// replies the test releases by hand, then counts radiant:remove_trace calls.
// usage: node remove_race_test.js <object.js> <trace_leak_fix.js>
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
    then(cb) { return d.done(cb); },
  };
  return d;
}

function run(withFix, scenario) {
  const pendingInstalls = [];   // { keys, d }
  const removes = [];           // [uri, call_id]
  let nextCallId = 100;
  const ctx = {
    console: { log() {}, error() {} },
    setTimeout: (fn) => { queue.push(fn); return 0; },
    clearTimeout() {},
    JSON, Object, Array, Date, Math, String, Number,
  };
  const queue = [];
  const flush = () => { while (queue.length) queue.shift()(); };
  ctx.window = ctx; ctx.top = {}; ctx.document = {};
  ctx.SimpleClass = { extend(proto) { function C(...a) { if (this.init) this.init(...a); } C.prototype = proto; return C; } };
  ctx._ = { each(o, fn) { if (Array.isArray(o)) o.slice().forEach((v, i) => fn(v, i)); else Object.keys(o || {}).forEach(k => fn(o[k], k)); } };
  const $ = (x) => ({ on() {}, trigger() {}, ready() {} });
  $.Deferred = Deferred;
  $.isEmptyObject = (o) => Object.keys(o).length === 0;
  $.each = (o, fn) => Object.keys(o || {}).forEach(k => fn(k, o[k]));
  $.ajax = (opts) => {
    const d = Deferred();
    const url = opts.url || '';
    if (url.includes('radiant:install_traces')) {
      pendingInstalls.push({ keys: JSON.parse(opts.data), d });
    } else if (url.includes('radiant:remove_trace')) {
      removes.push(JSON.parse(opts.data));
      d.resolve({});
    }   // everything else (get_events long poll) never answers
    d.abort = () => {};
    return d;
  };
  ctx.$ = ctx.jQuery = $;
  ctx.radiant = { assert(c, m) { if (!c) throw new Error(m); } };
  vm.createContext(ctx);
  vm.runInContext(fs.readFileSync(objectJs, 'utf8').replace(/^﻿/, ''), ctx, { filename: 'object.js' });
  ctx.RadiantTrace = undefined;   // only the second patch of the fix file applies here
  if (withFix) vm.runInContext(fs.readFileSync(fixJs, 'utf8').replace(/^﻿/, ''), ctx, { filename: 'trace_leak_fix.js' });
  const radiant = ctx.radiant;
  const reply = () => {   // the engine answers the oldest install batch
    const p = pendingInstalls.shift();
    const res = {};
    p.keys.forEach(k => { res[k] = nextCallId++; });
    p.d.resolve(res);
  };
  scenario(radiant, flush, reply);
  return { removes, tracers: Object.keys(radiant._tracerMap).length };
}

let failed = 0;
const check = (cond, msg) => { console.log((cond ? 'ok:   ' : 'FAIL: ') + msg); if (!cond) failed++; };

// 1. dropped before the install reply (the race)
for (const withFix of [false, true]) {
  const r = run(withFix, (radiant, flush, reply) => {
    const t = radiant.trace('object://game/42');
    flush();              // the batch request goes out
    t.destroy();          // the view drops it before the engine answers
    reply();              // now call id 100 arrives
  });
  const ids = r.removes.map(x => x[1]);
  check(withFix ? (ids.length === 1 && ids[0] === 100) : (ids.length === 1 && ids[0] == null),
        `race, ${withFix ? 'with fix' : 'vanilla '}: remove_trace sent with call id ${JSON.stringify(ids)}`);
}

// 2. normal: dropped after the reply, identical with and without the fix
for (const withFix of [false, true]) {
  const r = run(withFix, (radiant, flush, reply) => {
    const t = radiant.trace('object://game/7');
    flush(); reply();
    t.destroy();
  });
  check(JSON.stringify(r.removes) === JSON.stringify([['object://game/7', 100]]) && r.tracers === 0,
        `normal, ${withFix ? 'with fix' : 'vanilla '}: ${JSON.stringify(r.removes)}, tracers left ${r.tracers}`);
}

// 3. two views share a tracer; one drops early, the other keeps it: no remove at all
for (const withFix of [false, true]) {
  const r = run(withFix, (radiant, flush, reply) => {
    const a = radiant.trace('object://game/9');
    const b = radiant.trace('object://game/9');
    flush();
    a.destroy();
    reply();
  });
  check(r.removes.length === 0 && r.tracers === 1, `shared, ${withFix ? 'with fix' : 'vanilla '}: removes ${r.removes.length}, tracers ${r.tracers}`);
}

// 4. churn: 1000 traces each dropped before their reply, then re-traced later
for (const withFix of [false, true]) {
  const r = run(withFix, (radiant, flush, reply) => {
    for (let i = 0; i < 1000; i++) {
      const t = radiant.trace('object://game/' + (i % 50));
      flush();
      t.destroy();
      reply();
    }
  });
  const bad = r.removes.filter(x => x[1] == null).length;
  check(withFix ? bad === 0 && r.removes.length === 1000 : bad === 1000,
        `churn x1000, ${withFix ? 'with fix' : 'vanilla '}: ${r.removes.length} removes, ${bad} without a call id (engine traces leaked)`);
}

console.log(failed ? `FAILED ${failed}` : 'PASS');
process.exit(failed ? 1 : 0);
