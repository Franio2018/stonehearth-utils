# Engine patch (proxy version.dll)

Fixes in `stonehearthd.dll` (release-949 x64) applied in memory at game start.
Nothing on disk is modified apart from adding `version.dll` to the game folder.

| patch | problem | fix |
|---|---|---|
| ReadResponse | A UI response of 2 GB or more makes `radiant::chromium::Response::ReadResponse` compute a negative "bytes left". `memcpy` then gets it as a ~18 EB length, overruns CEF's 32 KB buffer and the game crashes (the 2026-12-10 and 2026-12-11 crash dumps). | one byte: `CMOVGE` -> `CMOVAE` (compare unsigned) at rva `0x29F097` |
| Coalesce trace updates | The UI long-polls `radiant:get_events`. The engine appends every event for the UI session to one JSON array (`FUN_181108ea0`), and every trace update carries the full JSON of the traced object. When the UI stalls, the array grows by every update of every trace and the next response reaches gigabytes (the +4..11 GB spikes before the crashes). | hook on the append (its jump thunk at rva `0x3689F` is redirected). Once the session queue holds >= 512 events, a new `radiant_call_progress` event replaces the older queued progress event of the same `call_id` in place: only the latest state of each trace is kept, at the queue position of the older one. Other events are untouched. O(1) per event: a direct-mapped `call_id` -> position table, checked on every use. Below the threshold nothing changes. |

## Install / remove

1. Build (any machine): `build.cmd`, or with zig directly:
   `zig cc -target x86_64-windows-gnu -shared -O2 -s -o version.dll version_proxy.c`
2. Copy `version.dll` into the game's `x64` folder (next to `Stonehearth.exe`).
3. Start the game. Check `x64\stonehearth_patch.log`: it should end with
   `2 of 2 patches active`. While coalescing works, the log shows
   `coalesced N superseded trace updates so far` (first time, then every 10,000).

Remove: delete `x64\version.dll`.

Settings (optional), `x64\stonehearth_patch.ini`:

```ini
[patch]
coalesce_threshold=512   ; queue length where coalescing starts; 0 = off
trace_stats=0            ; N > 0: every N seconds log trace update statistics
disable=0                ; 1 = keep the DLL but apply no patches
```

`trace_stats` is for diagnostics. Each period it logs the number of
progress events appended, how many distinct calls sent them, the longest UI
event queue, and the 20 calls that sent the most:

```
trace stats 60s: progress events 1140000, calls 2900, evictions 0, longest queue 3100, top call_id:count 5123:410000 ...
```

The UI maps a call id to the uri it traces:
`radiant._tracerMap[uri]._call_id`. Cost: about 0.2 us per event.

The environment variables `STONEHEARTH_COALESCE_THRESHOLD` and
`STONEHEARTH_PATCH_DISABLE=1` override the file.

## Safety checks

- Patches apply only to the exact engine build (PE timestamp `5C33BC76`,
  image size `03B31000`), otherwise none are applied and the log says why.
- Every patch site must hold the original bytes, otherwise no patch is applied
  (all or nothing).
- All `version.dll` functions are forwarded to `C:\Windows\System32\version.dll`.
  CEF helper processes (`Stonehearth.exe --type=...`, e.g. the renderer) load
  `stonehearthd.dll` too, but only get the forwarding; the log says
  `CEF helper process (--type=...): proxy only, no patches`.

## Tests (laptop, without running the game)

Against the real `stonehearthd.dll` mapped without running its code
(`LoadLibraryEx(DONT_RESOLVE_DLL_REFERENCES)`):
- original engine: bytes `480f4dc2` -> `480f43c2`, and the append hook installs: status 2;
- tampered patch site: refused, bytes untouched;
- `STONEHEARTH_PATCH_DISABLE=1`: proxy only;
- `--type=renderer` on the command line: bytes untouched after load; without
  it the patch is in place as soon as the DLL is loaded;
- different build (changed timestamp): refused;
- in every case `GetFileVersionInfoSizeW` through the proxy returns the same
  as the system `version.dll`.

Coalescing, with the engine fully loaded in a test process and event queues
built by the engine's own libjson functions, in the same shape as
`FUN_181108ea0` builds them:
- threshold 4, events `P1:1 P2:1 P3:1 D9:1 P1:2 P2:2 P5:1 P1:3` -> `P1:3 P2:2 P3:1 D9:1 P5:1`
  (calls 1 and 2 keep only their newest state, in the place of the first one;
  the done event stays);
- threshold 100: unchanged;
- 150,000 updates of 100 calls: the queue stays at 100 events and private memory
  stays flat (35 -> 35 MB; without coalescing 35 -> 253 MB), so dropped events are
  freed completely;
- cost per update with 5,000 calls queued (20,000 random updates): 3 us, against
  373 us for the first version, which walked back through the queue. The same at
  300 and 40,000 calls (2-4 us). Every call keeps its newest state; at 40,000
  calls about 2.5% of updates hit a table slot held by another call and are not
  coalesced.

The first version (1C42F433) searched the queue on every update. In game, with
a long-open citizen manager at 4x, the UI fell behind and the search took a
whole thread (43% of CPU samples, WPR 2026-12-11), which slowed the UI further.
Not covered outside the game: the session lookup inside the hook (the real
UI reactor) and the redirected thunk under real calls. Test in game with a low
`coalesce_threshold` (e.g. 8) so coalescing runs during normal play.
