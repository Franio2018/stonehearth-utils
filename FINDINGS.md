# Findings: Stonehearth long-session memory growth and crash

Heavily modded game (release-949 x64, ACE + ~30 mods), one town of 30 hearthlings.
Measured with the tools in this repo (`session_monitor`, `memory_probe`, `sim_probe`,
`leak_probe`, `analysis/analyze_session`).

## Fixed earlier
- **UI trace leak** (`trace_leak_fix`): vanilla `RadiantTrace` never destroyed grandchild
  traces, so the CEF UI process ran out of memory. With the fix the UI trace count stays flat
  (~930 traces over a whole session).

## 2026-12-10: unattended session at 4x game speed

The game was started and driven without a player (`tools/start_session.ps1`, `tools/run_timeline.ps1`),
AFK at the hidden third speed (4x). It crashed after 31 minutes, before the planned pause phases.

### 1. The memory is held by the engine (C++), not by Lua
- Server Lua heap stayed between 500 and 650 MB for the whole run.
- The game process grew by ~10 GB, almost all of it as 16 MB private heap segments
  (`native.csv`), i.e. many small C++ allocations. Mapped files and DLL images stayed flat.
- Event listeners and entities created from Lua churn a lot (~700k listeners made per 10 min)
  but the live counts stay in a band (60-74k listeners, entities +1.1k), far too little for GBs.

### 2. The growth is driven by the simulation
- 4x speed: ~220 MB/min. 1x speed (earlier sessions, same town): ~27 MB/min.
- The only engine perf counter (`radiant:get_perf_counters`) that rose steadily with memory
  was `topology:map_colors` (40 -> 3060). A* pathfinder counts fluctuate without a trend.
  This is a correlation in time, not yet proof.

### 3. The crash is triggered by the UI
Same sequence as on 2026-11-07:
- The CEF UI processes grow to ~2.2 GB; the UI JS heap goes from ~470 MB to ~950 MB while
  DOM nodes, Ember views and traces stay flat (a second UI-side growth, not the trace leak).
- A CEF child process dies; at that moment the game process allocates +4 to +11 GB within
  ~15 s (9 -> 20 GB, 0 GB commit left). The first time it recovered, the second time the game died.

**Conclusion:** the engine leaks steadily under simulation load (not fixable from mods), but
what turns it into a crash is the UI process dying. Keeping the UI alive is the part a mod can
fix; reducing the simulation work that feeds the engine is the other lever.

### Next
- Sample the UI JS heap (`ui_probe/ui_heap_sample`) before it reaches ~2 GB to find the JS
  code holding ~1 GB.
- Check what drives `topology:map_colors` (terrain / building / mining changes).
- The Lua object census in `memory_probe` cannot run in game: the game's Lua has no `debug`
  library ("debug library not available").

### Load time (~5.5 min for ~2.5 GB of data)
Disk is not the bottleneck (reading the save: 13.6 s). Most of the time is JSON/Lua work of
the mods: ACE item catalog at startup 77 s, a full module reload when the mod list differs from
the save's (~25 s, avoidable by saving once with the current mods), catalog again on client and
server (30 s), server services start (~70 s).

## Notes for running tests
- In the mods-mismatch dialog use **Continue Anyway**; "Apply Mod Changes" switches to the
  save's mod list and drops mods added later.
- A mod manifest needs `"info": { "version": 3 }`; with 1 the game skips the mod
  ("Module X version 1 is out of data (expected: 3)").
- The UI can stay black at startup if the game window is not in the foreground;
  `tools/start_session.ps1` re-runs the UI module loading.
