// startup_fix: prepended to stonehearth/ui/root/js/app.js by install.ps1.
//
// App.init asks the engine for radiant:get_modules and
// radiant:get_loaded_manifests about 0.3 s after the UI page loads. With a
// big mod list the engine is still loading (83 s on a 30-citizen ACE setup,
// ACE's item catalog alone ~43 s), so the HTTP requests get no answer within
// their 60 s ajax timeout. App never asks again: it stays deferred and the
// title screen never appears. The same calls are answered at once afterwards.
//
// This asks again when one of the startup's read-only calls failed WITHOUT
// any answer from the engine (a timeout). An error answer from the engine
// is passed through unchanged, and so is every other call.
(function () {
   if (typeof radiant === 'undefined' || typeof radiant.call !== 'function' || radiant.startupFix) {
      return;
   }
   var MAX_ATTEMPTS = 6;
   var DELAY_MS = 1000;
   var CALLS = { 'radiant:get_modules': true, 'radiant:get_loaded_manifests': true, 'radiant:get_config': true };
   var OBJ_CALLS = { 'stonehearth.game_creation sign_in_command': true };
   var stats = radiant.startupFix = { retried: 0, gaveUp: 0 };

   function withRetry(name, issue) {
      var result = $.Deferred();
      var attempt = 0;
      function once() {
         attempt++;
         issue()
            .progress(function () { result.notify.apply(result, arguments); })
            .done(function () { result.resolve.apply(result, arguments); })
            .fail(function (e) {
               var noAnswer = !e || e.error === undefined || e.error === null || e.error === '';
               if (noAnswer && attempt < MAX_ATTEMPTS) {
                  stats.retried++;
                  console.log('startup_fix: no answer to ' + name + ' (attempt ' + attempt + '), asking again');
                  setTimeout(once, DELAY_MS);
               } else {
                  if (noAnswer) {
                     stats.gaveUp++;
                  }
                  result.reject.apply(result, arguments);
               }
            });
      }
      once();
      return result.promise();
   }

   var originalCall = radiant.call;
   radiant.call = function (fn) {
      var self = this, args = arguments;
      if (!CALLS[fn]) {
         return originalCall.apply(self, args);
      }
      return withRetry(fn, function () { return originalCall.apply(self, args); });
   };

   var originalCallObj = radiant.call_obj;
   if (typeof originalCallObj === 'function') {
      radiant.call_obj = function (obj, fn) {
         var self = this, args = arguments;
         if (typeof obj !== 'string' || !OBJ_CALLS[obj + ' ' + fn]) {
            return originalCallObj.apply(self, args);
         }
         return withRetry(obj + ' ' + fn, function () { return originalCallObj.apply(self, args); });
      };
   }
})();
