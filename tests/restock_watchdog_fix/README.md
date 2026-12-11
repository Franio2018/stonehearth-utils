# restock_watchdog_fix test

Lua 5.1 (lupa), no `debug` library, against the real `restock_director.lua`
of ACE's Workshop build (GitHub `a14d0943`) and of GitHub HEAD. The watchdog
condition is copied verbatim from ACE's `ace_inventory.lua`. Twelve game hours,
watchdog every 30 min, reboots counted without and with the mod:

| case | without | with |
|---|---|---|
| nobody asks the director (NPC faction, unused) | 3 | 0 |
| workers ask every 10 min, nothing restocked | 3 | 3 |
| workers ask, a restock every hour | 0 | 0 |
| workers asked only in the first hour | 3 | 0 |

Run like the spatial_cache_fix test (same `run.py`, the vanilla folder argument is unused):

```
python ../spatial_cache_fix/run.py <ace a14d0943 dir> <ace HEAD dir> - ../../restock_watchdog_fix/restock_watchdog_fix_server.lua test.lua
```
