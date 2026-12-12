# Stonehearth Utils

Mods and tools from an investigation into why a grown, modded Stonehearth town
(ACE and others) lags harder and harder and then crashes about an hour into a
session.

## Mods

| Mod | What it does |
|-----|--------------|
| [trace_leak_fix](trace_leak_fix/) | **The fix.** Patches a UI memory leak in vanilla `RadiantTrace` that piles up duplicate traces of the same entities until the UI process runs out of memory. Works with vanilla and ACE. Details and measurements in [its README](trace_leak_fix/README.md). |
| [spatial_cache_fix](spatial_cache_fix/) | Needs ACE (Workshop build of 2026-12-08). Stops ACE's restock errands, harvest field thinks and restock watchdog reboots from creating a new engine spatial cache each time. Each cache is never freed and is updated on every mob move, so they cost memory and CPU per move. Checks the code it patches first and does nothing on an ACE that is already fixed. Logs what it did every 5 minutes. |
| [restock_watchdog_fix](restock_watchdog_fix/) | Needs ACE (Workshop build of 2026-12-08). ACE's restock watchdog rebuilds a director that has items queued and no success for 3 game hours, which also hits directors nobody uses (NPC factions), over and over (77 rebuilds an hour at 4x). Each rebuild re-registers every storage and rescans every item. Brings ACE's own fix (GitHub 375d2ca1): idle time counts from the last time a worker asked. Does nothing on an ACE that has it. Logs avoided rebuilds every 5 minutes. |
| [memory_probe](memory_probe/) | Diagnostic. Logs Lua memory and frame stalls on server and client once a minute to `stonehearth.log`. |
| [storage_throttle](storage_throttle/) | Experimental, needs ACE. Coalesces public storage updates to at most one every 2 s. Measurements showed little effect, so it is kept only for reference. |

Install a mod by copying its folder into `Stonehearth/mods/` (or use
`dist/trace_leak_fix.smod`) and enabling it in the game's mod list. When you
load an existing save, choose "Apply Mod Changes", then "Continue".

## Engine analysis (Ghidra)

The 2026-12 measurements point at native memory in the engine
(`x64/stonehearthd.dll`), not at Lua. `engine_analysis/analyze_engine.ps1` runs
an unattended Ghidra analysis of that DLL on a machine with enough RAM
(~16 GB free; 8 GB runs out), runs the first queries (code referencing
`topology:map_colors`, `_colorCounts` and engine config keys, RTTI classes,
topology class methods) and packs the Ghidra project for moving to another PC.
`engine_analysis/PROMPT.md` is a ready prompt for an agent on that machine.

`engine_analysis/record_wpr.ps1` attaches the Windows Performance Recorder to a
running game: 2 minutes of CPU sampling, then heap stack tracking with two heap
snapshots 10 minutes apart. Allocations still alive in the second snapshot,
with the call stacks that made them, are the leak candidates; the CPU samples
show which engine functions cost the most time. Needs administrator rights
(one UAC prompt).

The results contain decompiled game code and stay local: nothing from the
work folder (`%USERPROFILE%
e`) belongs in this repository.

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
