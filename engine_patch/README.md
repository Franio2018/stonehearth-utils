# Engine patch (proxy version.dll)

Fixes in `stonehearthd.dll` (release-949 x64) applied in memory at game start.
Nothing on disk is modified apart from adding `version.dll` to the game folder.

| patch | problem | fix |
|---|---|---|
| ReadResponse | A UI response of 2 GB or more makes `radiant::chromium::Response::ReadResponse` compute a negative "bytes left". `memcpy` then gets it as a ~18 EB length, overruns CEF's 32 KB buffer and the game crashes (the 2026-12-10 and 2026-12-11 crash dumps). | one byte: `CMOVGE` -> `CMOVAE` (compare unsigned) at rva `0x29F097` |

Planned: merging queued trace updates per call in the UI event queue, so
`radiant:get_events` responses cannot grow to gigabytes while the UI stalls.

## Install / remove

1. Build (any machine): `build.cmd`, or with zig directly:
   `zig cc -target x86_64-windows-gnu -shared -O2 -s -o version.dll version_proxy.c`
2. Copy `version.dll` into the game's `x64` folder (next to `Stonehearth.exe`).
3. Start the game. Check `x64\stonehearth_patch.log`: it should end with
   `1 of 1 patches active`.

Remove: delete `x64\version.dll`. Keep the DLL but apply no patches: set
`STONEHEARTH_PATCH_DISABLE=1` in the environment the game starts with.

## Safety checks

- Patches apply only to the exact engine build (PE timestamp `5C33BC76`,
  image size `03B31000`), otherwise none are applied and the log says why.
- Every patch site must hold the original bytes, otherwise no patch is applied
  (all or nothing).
- All `version.dll` functions are forwarded to `C:\Windows\System32\version.dll`.
  CEF helper processes that load the DLL only get the forwarding.

## Tests (laptop, without running the game)

Against the real `stonehearthd.dll` mapped without running its code
(`LoadLibraryEx(DONT_RESOLVE_DLL_REFERENCES)`):
- original engine: bytes `480f4dc2` -> `480f43c2`, status 1;
- tampered patch site: refused, bytes untouched;
- `STONEHEARTH_PATCH_DISABLE=1`: proxy only;
- different build (changed timestamp): refused;
- in every case `GetFileVersionInfoSizeW` through the proxy returns the same
  as the system `version.dll`.
