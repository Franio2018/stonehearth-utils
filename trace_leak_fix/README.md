# Trace Leak Fix

Fixes a memory leak in Stonehearth's UI that makes long sessions lag harder and
harder until the UI (or the whole game) crashes, usually after 45-60 minutes in
a grown town.

Works with vanilla and with ACE. UI-only: it changes no game data and is safe
to add to or remove from an existing save.

## The bug

The UI keeps itself up to date through `RadiantTrace`
(`radiant/js/radiant/trace.js`). A trace of an object also traces the objects
it references, which can trace their own references, and so on.

When a traced object changes, `_expand_uri` re-expands it and destroys the
previous child traces. It destroys only the **direct** children, though. Their
children (grandchildren and deeper) are never destroyed. They stay installed,
keep receiving updates from the game and keep re-expanding their own subtrees.

Views that stay open for the whole session (unit frame, town, bulletins, ...)
therefore pile up duplicate traces of the same entities:

- every update fires more and more callbacks, so the UI gets slower over time;
- every leaked trace keeps its jQuery Deferreds and Ember objects alive, so the
  UI process grows until Chromium runs out of memory (crash `0xe0000008` in
  `KERNELBASE.dll`, UI goes unresponsive while the simulation keeps running);
- the game keeps sending updates for every trace that was never uninstalled.

## The fix

Each trace remembers the traces created while expanding it. When a trace is
replaced or destroyed, its whole subtree is destroyed with it. A trace that is
removed while its tracer is still notifying no longer re-expands (that would
install traces nobody owns).

## Second bug: engine traces left running (2026-12)

`radiant.trace(uri)` creates a `Tracer` (`radiant/js/radiant/object.js`) whose
engine call id arrives later, in the reply to a batched
`radiant:install_traces` request. If the tracer's last trace is destroyed
before that reply, `removeTrace` sends `radiant:remove_trace(uri, undefined)`.
The engine cannot match it, so the engine-side trace stays installed for the
rest of the session and keeps producing updates nobody reads. The slower the
engine answers, the more traces fall into that window. In a long game at 4x the
engine's rate of discarded trace updates grew 18-fold in the first hour (to
about 18,000 a second) while the UI's own tracer count stayed flat, and the
client's frame rate fell with it.

The mod now makes such a tracer remove its engine trace as soon as the call id
arrives (`radiant.trace_remove_fix_stats` counts them). Tested in Node against
the game's own `object.js` with install replies released by hand
(`tests/trace_leak_fix/remove_race_test.js`): 1000 traces dropped before their
reply leave 1000 engine traces running in vanilla and none with the mod;
traces dropped after the reply and tracers shared by two views behave exactly
as before.

## Measurements (one modded town, 25 citizens, game left AFK at 1x)

|                                | without fix            | with fix          |
|--------------------------------|------------------------|-------------------|
| traces of one citizen          | 101 -> 175 in ~10 min  | 5, flat for 4 h   |
| all traces                     | growing                | 1200 -> 1092      |
| UI process memory              | 540 MB -> 2.1 GB, crash at 43 min | 600-750 MB for 3 h |
| session length                 | UI crash after 43 min  | 4 h, still responsive |

After about 3 hours the UI's JS heap starts growing again from a second,
smaller source that this mod does not address yet.
