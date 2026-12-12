// Trace Leak Fix
//
// RadiantTrace (radiant/js/radiant/trace.js) expands a uri into a tree of
// traces. Each time a traced object changes, its children are re-expanded and
// the old child traces are destroyed - but only the direct children. Their own
// children (grandchildren and deeper) are never destroyed, so they stay
// installed, keep receiving updates and keep re-expanding forever. A view that
// is open all session (unit frame, town, bulletins...) therefore piles up
// duplicate traces of the same entities: memory in the UI process grows until
// it runs out, and every update fires more and more callbacks.
//
// This makes each trace own the traces created while expanding it, and
// destroys the whole subtree when the trace is replaced or destroyed.
(function () {
   if (!window.RadiantTrace || RadiantTrace.prototype._trace_leak_fix) {
      return;
   }
   var proto = RadiantTrace.prototype;
   proto._trace_leak_fix = true;

   proto._destroyTraceTree = function (t) {
      var self = this;
      t._tlf_dead = true;
      delete self._traces[t.get_id()];
      t.destroy();
      var children = t._tlf_children;
      t._tlf_children = null;
      radiant.each(children, function (_, c) {
         self._destroyTraceTree(c);
      });
   };

   proto._destroyAllTraces = function () {
      $.each(this._traces, function (i, trace) {
         trace._tlf_dead = true;
         trace.destroy();
      });
      this._top_deferred = null;
      this._traces = {};
   };

   proto._expand_uri = function (uri, properties, level) {
      var self = this;
      var previousTraces, childDeferred;
      var deferred = $.Deferred();
      var trace = radiant.trace(uri);
      trace
         .progress(function (json) {
            // A trace removed while its tracer is notifying still gets this
            // update; expanding it would install traces nobody owns.
            if (trace._tlf_dead || self._destroyed) {
               return;
            }
            if (json) {
               var tracesToDelete = previousTraces;
               [childDeferred, previousTraces] = self._expand_object(json, properties, level != undefined ? level + 1 : 0);
               trace._tlf_children = previousTraces;
               childDeferred
                  .progress(function (eobj) {
                     deferred.notify(eobj);
                  })
                  .fail(function (o) {
                     deferred.reject(o);
                  });
               radiant.each(tracesToDelete, function (_, t) {  // Must be after, to avoid uninstalling traces that we may just reinstall immediately.
                  self._destroyTraceTree(t);
               });
            } else {
               deferred.notify(null);
            }
         })
         .fail(function (o) {
            deferred.reject(o);
         });
      self._traces[trace.get_id()] = trace;
      return [deferred, [trace]];
   };

   console.log('trace_leak_fix: RadiantTrace patched');
})();

// Engine traces that keep running after radiant:remove_trace
//
// When a Tracer (radiant/js/radiant/object.js) loses its last trace it sends
// radiant:remove_trace(uri, call_id), but for some traces the engine keeps
// streaming updates anyway. Seen in game (2026-12-11): about 30 citizens'
// mood datastores were removed and re-traced every 6.4 s, each removal left
// an engine trace running at ~3 updates/s, and within half an hour ~3,850
// orphaned traces sent ~10,000 updates/s until the UI process ran out of
// memory.
//
// This keeps an emptied Tracer, and its engine trace, for GRACE_MS. If the
// same uri is traced again meanwhile, the new trace joins the existing Tracer
// (and gets its latest state) instead of installing a new engine trace, so
// re-tracing no longer leaks. Only a Tracer left unused for GRACE_MS is
// removed, the same way as before. Removal is never immediate, which also
// stays clear of removing an engine trace right after it was installed.
(function () {
   var GRACE_MS = 30000;
   if (!window.radiant || !radiant.trace || radiant.trace._trace_grace_fix) {
      return;
   }
   var patched = false;
   var stats = { kept: 0, reused: 0, removed: 0 };

   var patchTracer = function (proto) {
      if (patched || !proto || typeof proto.removeTrace !== 'function' || typeof proto.addTrace !== 'function') {
         return;
      }
      patched = true;
      var originalRemove = proto.removeTrace;
      var originalAdd = proto.addTrace;

      proto.addTrace = function (trace) {
         if (this._tlf_idle) {
            this._tlf_idle = false;
            stats.reused++;
         }
         return originalAdd.apply(this, arguments);
      };

      proto.removeTrace = function (trace) {
         var emptying = !this._protect_traces && this._traces.length === 1 && this._traces[0] === trace;
         if (!emptying) {
            return originalRemove.apply(this, arguments);
         }
         // Drop the trace but keep the Tracer in radiant._tracerMap for now.
         this._traces.splice(0, 1);
         delete trace._deferred;
         this._tlf_idle = true;
         this._tlf_idle_since = Date.now();
         stats.kept++;
         var self = this;
         if (!self._tlf_timer) {
            var check = function () {
               self._tlf_timer = null;
               if (!self._tlf_idle || self._traces.length > 0 || self._tracerMap[self._uri] !== self) {
                  return;   // reused, or replaced
               }
               var wait = GRACE_MS - (Date.now() - self._tlf_idle_since);
               if (wait > 0) {
                  self._tlf_timer = setTimeout(check, wait);
                  return;
               }
               // Unused for GRACE_MS: remove it exactly as the original does
               // when its last trace goes.
               self._tlf_idle = false;
               var placeholder = {};
               self._traces.push(placeholder);
               stats.removed++;
               originalRemove.call(self, placeholder);
            };
            self._tlf_timer = setTimeout(check, GRACE_MS);
         }
      };
      console.log('trace_leak_fix: Tracer grace period patched');
   };

   var originalTrace = radiant.trace;
   radiant.trace = function (uri) {
      var trace = originalTrace.apply(this, arguments);
      if (!patched && trace && trace._tracer) {
         patchTracer(Object.getPrototypeOf(trace._tracer));
      }
      return trace;
   };
   radiant.trace._trace_grace_fix = true;
   radiant.trace_grace_stats = stats;
})();
