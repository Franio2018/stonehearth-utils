// Leak Probe (UI side): diagnostics only.
//
// Every minute it sends one batch of measurements to the client Lua handler,
// which writes them to stonehearth.log:
//    [probe_metrics] ui js_heap_mb=180.2 dom_nodes=5400 ember_views=900 tracers=1200 ...
//    [probe_metrics] perf_server <engine counter>=<value> ...
//    [probe_metrics] perf_client <engine counter>=<value> ...
//
// tracers      uris the UI traces right now (each is a trace installed in the engine)
// ember_views  live Ember views; a view that is never destroyed keeps its traces
// perf_*       the engine's own performance counters, the ones the debugtools
//              "perfmon" window shows (radiant:get_perf_counters)
(function () {
   if (window.__leakProbe) {
      return;
   }
   var probe = window.__leakProbe = { server: null, client: null, started: false };
   var INTERVAL_MS = 60 * 1000;

   function count(obj) {
      var n = 0;
      if (obj) {
         for (var k in obj) {
            if (Object.prototype.hasOwnProperty.call(obj, k)) {
               n++;
            }
         }
      }
      return n;
   }

   function key(name) {
      return String(name).replace(/[\s=]+/g, '_');
   }

   function num(v) {
      var n = Number(v);
      return isFinite(n) ? Math.round(n * 1000) / 1000 : null;
   }

   function counterLine(label, data) {
      var parts = ['[probe_metrics]', label];
      $.each(data || [], function (i, d) {
         var v = d && num(d.value);
         if (v !== null) {
            parts.push(key(d.name) + '=' + v);
         }
      });
      return parts.join(' ');
   }

   function uiLine() {
      var parts = ['[probe_metrics]', 'ui'];
      function add(name, value) {
         var v = num(value);
         if (v !== null) {
            parts.push(name + '=' + v);
         }
      }
      try {
         if (window.performance && performance.memory) {
            add('js_heap_mb', performance.memory.usedJSHeapSize / 1048576);
            add('js_heap_total_mb', performance.memory.totalJSHeapSize / 1048576);
         }
      } catch (e) { }
      try { add('dom_nodes', document.getElementsByTagName('*').length); } catch (e) { }
      try { add('ember_views', count(Ember.View.views)); } catch (e) { }
      try { add('jquery_cache', count($.cache)); } catch (e) { }
      try { add('tracers', count(radiant._tracerMap)); } catch (e) { }
      try {
         var stats = radiant.get_tracer_map_stats();   // resets the per-call counters
         var progress = 0, done = 0, fail = 0;
         radiant.each(stats, function (k, v) {
            progress += v.progress;
            done += v.done;
            fail += v.fail;
         });
         add('tracer_updates', progress);
         add('tracer_done', done);
         add('tracer_fail', fail);
      } catch (e) { }
      return parts.join(' ');
   }

   function subscribe() {
      if (probe.started) {
         return;
      }
      probe.started = true;
      try {
         radiant.call('radiant:get_perf_counters').progress(function (data) {
            probe.server = data;
         });
      } catch (e) { }
      try {
         radiant.call('radiant:client:get_perf_counters').progress(function (data) {
            probe.client = data;
         });
      } catch (e) { }

      setInterval(function () {
         var lines = [uiLine()];
         if (probe.server) {
            lines.push(counterLine('perf_server', probe.server));
         }
         if (probe.client) {
            lines.push(counterLine('perf_client', probe.client));
         }
         try {
            radiant.call('leak_probe:log_ui', lines);
         } catch (e) { }
      }, INTERVAL_MS);
   }

   $(document).on('stonehearthReady', subscribe);
   // in case the event fired before this script ran
   setTimeout(function () {
      if (window.radiant && radiant.call) {
         subscribe();
      }
   }, 2 * 60 * 1000);
})();
