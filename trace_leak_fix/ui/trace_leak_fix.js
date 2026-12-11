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

// Engine traces left running when a trace is dropped early
//
// radiant.trace(uri) creates a Tracer (radiant/js/radiant/object.js) whose
// engine call id arrives later, in the reply to a batched
// radiant:install_traces request. If the Tracer's last trace is destroyed
// before that reply, removeTrace sends radiant:remove_trace(uri, undefined).
// The engine cannot match that, so the engine-side trace stays installed for
// the rest of the session and keeps producing updates nobody reads. The
// slower the engine answers, the more traces fall into that window, so the
// leak feeds itself: in a long game at 4x the engine ended up emitting about
// 18,000 discarded trace updates a second.
//
// This makes such a Tracer remove its engine trace as soon as the call id
// arrives. Everything else removeTrace does is unchanged.
(function () {
   if (!window.radiant || !radiant.trace || radiant.trace._trace_remove_fix) {
      return;
   }
   var patched = false;
   var stats = { deferred: 0, removed: 0 };

   var patchTracer = function (proto) {
      if (patched || !proto || typeof proto.removeTrace !== 'function' || typeof proto.setCallId !== 'function') {
         return;
      }
      patched = true;
      var originalRemove = proto.removeTrace;
      var originalSetCallId = proto.setCallId;

      proto.removeTrace = function (trace) {
         var emptying = !this._protect_traces && this._traces.length === 1 && this._traces[0] === trace;
         if (emptying && this._call_id === undefined) {
            // What the original does when the last trace goes, minus the
            // remove_trace call that cannot work yet.
            this._traces.splice(0, 1);
            if (this._tracerMap && this._tracerMap[this._uri] === this) {
               delete this._tracerMap[this._uri];
            }
            delete trace._deferred;
            this._trf_remove_when_installed = true;
            stats.deferred++;
            return;
         }
         return originalRemove.apply(this, arguments);
      };

      proto.setCallId = function (call_id) {
         var result = originalSetCallId.apply(this, arguments);
         if (this._trf_remove_when_installed) {
            this._trf_remove_when_installed = false;
            stats.removed++;
            radiant.call('radiant:remove_trace', this._uri, call_id);
         }
         return result;
      };
      console.log('trace_leak_fix: Tracer early-removal patched');
   };

   var originalTrace = radiant.trace;
   radiant.trace = function (uri) {
      var trace = originalTrace.apply(this, arguments);
      if (!patched && trace && trace._tracer) {
         patchTracer(Object.getPrototypeOf(trace._tracer));
      }
      return trace;
   };
   radiant.trace._trace_remove_fix = true;
   radiant.trace_remove_fix_stats = stats;
})();
