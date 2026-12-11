# spatial_cache_fix tests

Runs the mod in Lua 5.1 (through Python's `lupa`) against the real ACE files.
The game's API is replaced by stubs, and the AiService parts the fix depends on
(`filter_from_key`, `create_spatial_cache`) are copied from the game.
Like the game's sandbox, the test has no `debug` library.

Each scenario runs once without the mod and once with it, and compares the
number of engine spatial caches and the results:

- harvest field: ACE's `HarvestField:start_thinking`, plus three variants the
  mod must leave alone (vanilla, already shared, filter depending on the farmer),
- restock errands: ACE's real `RestockDirector:_generate_next_errand` and
  `NearbyItemSearch`, for the Workshop build and for the fixed GitHub HEAD,
- director reboots: `tostring(self)` keys and fullness listeners.

ACE files are not included. Put these three in one folder per ACE version:
`harvest_field_action.lua` (from `ai/actions/`), and `nearby_item_search.lua`
and `restock_director.lua` (from `services/server/inventory/`). Then run:

```
pip install lupa
python run.py <ace a14d0943 dir> <ace HEAD dir> <vanilla stonehearth/ai/actions dir> ../../spatial_cache_fix/spatial_cache_fix_server.lua test.lua
```

The Workshop build of 2026-12-08 matches GitHub `a14d0943` byte for byte
(after CRLF line endings). The vanilla folder comes from `stonehearth.smod`.
