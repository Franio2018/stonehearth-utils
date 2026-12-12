-- unreachable_fix on stubs plus the game's own AStarSearch and ItemSearch
-- (Lua 5.1, no debug library). Globals: MOD_FILE, ASTAR_FILE, ITEM_SEARCH_FILE.
debug = nil
local log, inits, intervals = {}, {}, {}
local clock = 1000
_host = { get_realtime = function() return clock end }

-- engine A*: hands its callbacks to the test
local last_pf
_radiant = { sim = { create_astar_path_finder = function(entity)
   local pf = { dests = 0 }
   function pf:set_source() return self end
   function pf:set_solved_cb(cb) self.solved = cb return self end
   function pf:set_search_exhausted_cb(cb) self.exhausted = cb return self end
   function pf:set_is_managed() return self end
   function pf:add_destination() self.dests = self.dests + 1 return self.dests end
   function pf:remove_destination() end
   function pf:start() end
   function pf:destroy() end
   function pf:get_id() return 1 end
   function pf:get_name() return 'astar' end
   last_pf = pf
   return pf
end } }

local ENTS = {}
local RADIANT_CLASS_MT = {}
function RADIANT_CLASS_MT:__call(...) local o = setmetatable({}, self); if o.__init then o:__init(...) end; return o end
local modules = {}
radiant = {
   class = function() local c = {}; c.__index = c; return setmetatable(c, RADIANT_CLASS_MT) end,
   shallow_copy = function(t) local c = {}; for k, v in pairs(t) do c[k] = v end; return c end,
   log = {
      write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end,
      create_logger = function()
         local l = {}
         return setmetatable(l, { __index = function() return function() return l end end })
      end,
   },
   events = { listen = function(_, ev, fn) inits[#inits + 1] = fn end },
   set_realtime_interval = function(_, _, fn) intervals[#intervals + 1] = fn end,
   entities = { get_entity = function(id) return ENTS[id] end },
   mods = { require = function(p) return assert(modules[p], p) end },
}
local real_require = require
require = function(name)
   if name == 'constants' then return { ai = { RESERVATION_LEASE_NAME = 'ai_reservation' } } end
   return real_require(name)
end
modules['stonehearth.components.pathfinder.astar_search'] = assert(loadfile(ASTAR_FILE))()
modules['stonehearth.components.item_finder.item_search'] = assert(loadfile(ITEM_SEARCH_FILE))()
local AStar = modules['stonehearth.components.pathfinder.astar_search']
local ItemSearch = modules['stonehearth.components.item_finder.item_search']

local function entity(id, uri)
   local e = { id = id, uri = uri }
   function e:get_id() return self.id end
   function e:get_uri() return self.uri end
   function e:is_valid() return true end
   ENTS[id] = e
   return e
end
local function P(x, y, z) return { x = x, y = y, z = z } end
local function find(text) for _, l in ipairs(log) do if l:find(text, 1, true) then return l end end end

assert(loadfile(MOD_FILE))()
for _, f in ipairs(inits) do f() end

local anya, monty = entity(1, 'anya'), entity(2, 'monty')
local candle, loot, stone = entity(42, 'bone_candle_holder_iconic'), entity(43, 'loot:currency:undead'), entity(44, 'hunk_of_stone')

-- one A* search of `who` from `start` to `dst`, ending with `outcome`
local function search(who, start, dst, outcome)
   local s = AStar(who, start)
   s:add_destination(dst, function() end, function() end)
   if outcome == 'exhausted' then
      last_pf.exhausted()
   else
      last_pf.solved({ get_destination = function() return dst end })
   end
end

-- an item search, as the item_finder component builds it; the engine finder hands found/reappraise to the test
local finder = {}
function finder:get_start_location() return P(0, 0, 0) end
function finder:set_found_cb(cb) self.found = cb return self end
function finder:set_exhausted_cb(cb) self.exhausted = cb return self end
function finder:set_reappraise_cb(cb) self.reappraise = cb return self end
function finder:start() end
function finder:destroy() end
local search_obj = ItemSearch(anya, finder, 'pickup', 'filter', true, 'player_1')
local offered, reappraised = {}, {}
local found_cb = function(item) offered[#offered + 1] = item:get_id(); return false end
local reappraise_cb = function(item) reappraised[#reappraised + 1] = item:get_id() end
search_obj:add_found_cb(found_cb)
search_obj:add_reappraise_cb(reappraise_cb)
local function offer(item) offered = {}; finder.found(item); return offered[1] == item:get_id() end
local function reappraise(item) reappraised = {}; finder.reappraise(item); return reappraised[1] == item:get_id() end

local failed = 0
local function check(cond, msg) print((cond and 'ok:   ' or 'FAIL: ') .. msg); if not cond then failed = failed + 1 end end

check(find('started (active)'), 'patched')
check(offer(candle) and reappraise(candle), 'offered before any failure')

-- two failures of anya from one spot: not enough
search(anya, P(0, 0, 0), candle, 'exhausted'); search(anya, P(1, 0, 0), candle, 'exhausted')
check(offer(candle), 'two failures from one requester and area: still offered')
-- a third, by monty from elsewhere: hidden
clock = clock + 5
search(monty, P(100, 0, 100), candle, 'exhausted')
check(not offer(candle), 'three failures from two requesters: hidden from item finder')
check(not reappraise(candle), 'hidden from reappraisal too')
check(offer(loot) and reappraise(loot), 'other items unaffected')

-- one requester failing a lot from the same area never hides an item
for i = 1, 6 do search(anya, P(i % 3, 0, 0), stone, 'exhausted') end
check(offer(stone), 'one requester in one area: never hidden')
-- but the same requester failing from two areas does (e.g. the restocking golem walking around)
search(anya, P(40, 0, 0), stone, 'exhausted')
check(not offer(stone), 'same requester, two areas: hidden')

-- marking expires after 60 s; new evidence marks it again for twice as long
clock = clock + 61
check(offer(candle), 'offered again after 60 s')
search(anya, P(0, 0, 0), candle, 'exhausted'); search(monty, P(100, 0, 100), candle, 'exhausted'); search(monty, P(100, 0, 100), candle, 'exhausted')
clock = clock + 100
check(not offer(candle), 'marked again for 120 s: still hidden after 100 s')

-- anybody reaching it clears it at once
search(monty, P(50, 0, 50), candle, 'solved')
check(offer(candle), 'solved path clears the marking')

-- the wrapped reappraise callback is removed properly
search_obj:remove_reappraise_cb(reappraise_cb)
check(next(search_obj._reappraise_cbs) == nil, 'reappraise callback removed')

intervals[1]()
for _, l in ipairs(log) do print(l) end
check(find('marked 2 destinations unreachable (1 again, longer), hid them from item finders 4 times, 1 cleared by a path; hidden now 0 (longest 0 s); marked: bone_candle_holder_iconic 2, hunk_of_stone 1'), 'report')
print(failed == 0 and 'PASS' or ('FAILED ' .. failed))
return failed
