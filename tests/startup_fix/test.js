// startup_fix: runs the app.js that install.ps1 built (prefix + the game's own app.js)
// against a fake engine. Usage: node test.js <built app.js>
'use strict';
const fs = require('fs');
const vm = require('vm');

// minimal jQuery Deferred: done / fail / progress / always / then / promise
function Deferred() {
   let state = 'pending', value = [];
   const cbs = { done: [], fail: [], progress: [] };
   const d = {
      done(f) { if (state === 'resolved') f(...value); else cbs.done.push(f); return d; },
      fail(f) { if (state === 'rejected') f(...value); else cbs.fail.push(f); return d; },
      progress(f) { cbs.progress.push(f); return d; },
      always(f) { return d.done(f).fail(f); },
      then(ok, bad) { return new Promise((res, rej) => d.done((...a) => res(ok ? ok(...a) : a[0])).fail((...a) => bad ? res(bad(...a)) : rej(a[0]))); },
      resolve(...a) { if (state === 'pending') { state = 'resolved'; value = a; cbs.done.forEach(f => f(...a)); } return d; },
      reject(...a) { if (state === 'pending') { state = 'rejected'; value = a; cbs.fail.forEach(f => f(...a)); } return d; },
      notify(...a) { cbs.progress.forEach(f => f(...a)); return d; },
      promise() { return d; },
      state() { return state; },
   };
   return d;
}

// the engine: every call is recorded and answered by the test
const calls = [];
function engineCall(name) {
   const d = Deferred();
   calls.push({ name, d });
   return d;
}
const radiant = {
   call(fn) { return engineCall(fn + (arguments[1] !== undefined ? ' ' + arguments[1] : '')); },
   call_obj(obj, fn) { return engineCall(obj + ' ' + fn); },
   report_error() {},
};
const timers = [];
const sandbox = {
   radiant, console: { log() {} }, Promise,
   $: { Deferred },
   setTimeout(fn) { timers.push(fn); return timers.length; },
   window: { location: { href: 'http://localhost/index.html' } },
   Ember: {
      Route: { extend: () => ({}) },
      Application: {
         createWithMixins(def) {
            const app = Object.assign({}, def);
            app._super = () => {};
            app.deferrals = 0;
            app.deferReadiness = () => { app.deferrals++; };
            app.advanceReadiness = () => { app.deferrals--; };
            for (const m of ['_loadConstants', '_loadUiConstants', '_loadJavaScripts', '_loadCsss', '_loadTemplates', '_loadLocales']) {
               app[m] = () => [];
            }
            app._loadGameServices = () => {};
            app.Router = { map() {} };
            app.init();
            return app;
         },
      },
   },
};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);

let failed = 0;
function check(cond, msg) { console.log((cond ? 'ok:   ' : 'FAIL: ') + msg); if (!cond) failed++; }
const open = name => calls.filter(c => c.name === name && c.d.state() === 'pending');
function runTimers() { const t = timers.splice(0); t.forEach(f => f()); }
const tick = () => new Promise(r => setImmediate(r));

(async () => {
   const App = sandbox.App;
   check(radiant.startupFix && radiant.startupFix.retried === 0, 'prefix installed before App.init');
   check(App.deferrals === 1, 'App deferred at start');
   check(open('radiant:get_modules').length === 1 && open('radiant:get_loaded_manifests').length === 1, 'startup calls issued');
   check(open('stonehearth.game_creation sign_in_command').length === 1, 'sign-in call issued');

   // the engine is still loading: no answer within 60 s (object.js rejects with { error: responseText = undefined })
   for (const n of ['radiant:get_modules', 'radiant:get_loaded_manifests', 'stonehearth.game_creation sign_in_command']) {
      open(n)[0].d.reject({ error: undefined });
   }
   check(App.deferrals === 1 && timers.length === 3, 'timeouts: still deferred, retries scheduled');
   runTimers();
   check(open('radiant:get_modules').length === 1 && open('radiant:get_loaded_manifests').length === 1, 'asked again');

   // now the engine answers
   open('radiant:get_modules')[0].d.resolve({ stonehearth: {} });
   open('radiant:get_loaded_manifests')[0].d.resolve({});
   open('stonehearth.game_creation sign_in_command')[0].d.resolve({ current_save_version: 7, product_version_string: 'x' });
   await tick(); await tick();
   check(App._moduleData && App._moduleData.stonehearth, 'module data set');
   check(App.deferrals === 0, 'App ready (title screen can show)');
   check(App.currentSaveVersion === 7, 'sign-in data set');
   check(radiant.startupFix.retried === 3, 'three retries counted');

   // an error answer from the engine is not retried
   let errSeen = null;
   radiant.call('radiant:get_config', 'language').fail(e => { errSeen = e; });
   open('radiant:get_config language')[0].d.reject({ error: 'no such key' });
   check(errSeen && errSeen.error === 'no such key' && timers.length === 0, 'engine error passed through, no retry');

   // gives up after 6 attempts without an answer
   let gaveUp = false;
   radiant.call('radiant:get_config', 'language').fail(() => { gaveUp = true; });
   for (let i = 0; i < 6; i++) {
      open('radiant:get_config language')[0].d.reject({ error: undefined });
      runTimers();
   }
   check(gaveUp && radiant.startupFix.gaveUp === 1, 'gives up after 6 attempts');

   // other calls are untouched: the caller gets the engine's own deferred
   const before = calls.length;
   const d = radiant.call('stonehearth:some_command', 1);
   check(calls.length === before + 1 && d === calls[calls.length - 1].d, 'other calls passed through as is');
   d.reject({ error: undefined });
   check(timers.length === 0, 'other calls never retried');

   console.log(failed === 0 ? 'PASS' : 'FAILED ' + failed);
   process.exit(failed);
})();
