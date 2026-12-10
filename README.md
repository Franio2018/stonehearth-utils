# Stonehearth Utils

Mods and tools from an investigation into why a grown, modded Stonehearth town
(ACE and others) lags harder and harder and then crashes about an hour into a
session.

## Mods

| Mod | What it does |
|-----|--------------|
| [trace_leak_fix](trace_leak_fix/) | **The fix.** Patches a UI memory leak in vanilla `RadiantTrace` that piles up duplicate traces of the same entities until the UI process runs out of memory. Works with vanilla and ACE. Details and measurements in [its README](trace_leak_fix/README.md). |
| [memory_probe](memory_probe/) | Diagnostic. Logs Lua memory and frame stalls on server and client once a minute to `stonehearth.log`. Every 15 minutes it also takes a census of all live Lua objects (by class, closure, table path, coroutine, userdata) and logs the biggest groups, the ones that grew most since the first census and the largest tables, to show what a Lua-side leak is made of. The census pauses the game for a few seconds in a big town. |
| [leak_probe](leak_probe/) | Diagnostic. Counts engine traces, event listeners and entities by the file:line that created them, logs game pauses, the engine's perf counters and UI heap/DOM/trace counts. |
| [load_switch](load_switch/) | Diagnostic. Turns off single simulation load sources (hydrology, farm sunlight checks, scenario polling) from `user_settings.json` for A/B tests. |
| [storage_throttle](storage_throttle/) | Experimental, needs ACE. Coalesces public storage updates to at most one every 2 s. Measurements showed little effect, so it is kept only for reference. |

Install a mod by copying its folder into `Stonehearth/mods/` (or use
`dist/trace_leak_fix.smod`) and enabling it in the game's mod list. When you
load an existing save, choose "Apply Mod Changes", then "Continue".

## Investigation tools

See [TESTING.md](TESTING.md) (Polish) for the test protocol.
`tools/prepare_test` sets up a session, `session_monitor` records process and
address-space memory, `analysis/analyze_session` ranks every measured series by
how closely it follows memory growth, and `ui_probe/ui_heap_sample` shows which
UI JavaScript keeps memory alive.

## Measurements

`logs/2026-10-20_afk_4h_trace_fix/` holds the per-minute measurements from a
4-hour AFK run with the fix and from a run without it (memory of the main and UI
processes, trace counts, a UI allocation profile). Raw game logs are not
included.

## Reporting

[trace_leak_fix/REPORT_for_ACE.md](trace_leak_fix/REPORT_for_ACE.md) is the bug
report sent to the ACE developers.

## License

[MIT](LICENSE). Feel free to merge the fix into ACE or the base game.
