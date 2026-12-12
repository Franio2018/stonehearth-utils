-- path_probe on stubs plus the game's own AStarSearch (Lua 5.1, no debug library).
-- Globals: MOD_FILE, ASTAR_FILE (stonehearth/components/pathfinder/astar_search.lua).
debug = nil
local log, inits, intervals, made = {}, {}, {}, 0
local clock = 0
_host = { get_realtime = function() return clock end }

-- engine factories; the astar one returns a chainable fake that hands its callbacks to the test
local last_astar
local function factory() return function(entity, ...) made = made + 1; return { entity = entity } end end
local function astar_factory(entity)
   made = made + 1
   local pf = { entity = entity, dests = 0 }
   function pf:set_source() return self end
   function pf:set_solved_cb(cb) self.solved = cb return self end
   function pf:set_search_exhausted_cb(cb) self.exhausted = cb return self end
   function pf:set_is_managed() return self end
   function pf:add_destination() self.dests = self.dests + 1 return self.dests end
   function pf:remove_destination() end
   function pf:start() end
   function pf:destroy() self.destroyed = true end
   function pf:get_id() return 1 end
   function pf:get_name() return 'astar' end
   last_astar = pf
   return pf
end
ENTS = {}
stonehearth = { inventory = { get_inventory = function() return nil end } }
_radiant = { csg = { Point3 = function(x, y, z) return { x = x, y = y, z = z } end }, sim = { create_astar_path_finder = astar_factory, create_direct_path_finder = factory(), create_item_finder = factory(),
   topology = { are_connected = function(a, b) return a.uri ~= 'stonehearth_ace:golem' end } } }

local RADIANT_CLASS_MT = {}
function RADIANT_CLASS_MT:__call(...) local o = setmetatable({}, self); if o.__init then o:__init(...) end; return o end
local AStar
radiant = {
   class = function() local c = {}; c.__index = c; return setmetatable(c, RADIANT_CLASS_MT) end,
   log = {
      write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end,
      create_logger = function() return setmetatable({}, { __index = function() return function() end end }) end,
   },
   events = { listen = function(_, ev, fn) inits[#inits + 1] = fn end },
   set_realtime_interval = function(_, _, fn) intervals[#intervals + 1] = fn end,
   mods = { require = function(p) assert(p == 'stonehearth.components.pathfinder.astar_search'); return AStar end },
   entities = { get_custom_name = function(e) return e.name end, get_world_grid_location = function(e) return e.loc end,
                get_entity = function(id) return ENTS[id] end, get_player_id = function() return 'player_1' end },
   -- unstandable: x = 10 (the AHEAD start) and every block off the y = 0 floor
   terrain = { is_standable = function(a, b) local p = b or a; return p.x ~= 10 and p.y == 0 end },
}
AStar = assert(loadfile(ASTAR_FILE))()

local function P(x, y, z) return { x = x, y = y, z = z } end
local ROOT = { get_id = function() return 1 end }
local function e(uri, id, name)
   local o = { uri = uri, name = name, loc = P(0, 0, 0), get_uri = function() return uri end, get_id = function() return id or 1 end,
               get_component = function() return { get_parent = function() return ROOT end } end }
   ENTS[id or 1] = o
   return o
end
local HERE, AHEAD = P(0, 0, 0), P(10, 0, 0)   -- AHEAD is unstandable
local function find(text) for _, l in ipairs(log) do if l:find(text, 1, true) then return l end end end

assert(loadfile(MOD_FILE))()
for _, f in ipairs(inits) do f() end

-- factory counting
local sheep, hearthling, golem = e('stonehearth:animals:sheep'), e('stonehearth:male_1', 1, 'Lane Killian'), e('stonehearth_ace:golem')
for i = 1, 70 do _radiant.sim.create_direct_path_finder(sheep) end
for i = 1, 20 do _radiant.sim.create_direct_path_finder(hearthling) end
_radiant.sim.create_item_finder(hearthling, 'ifc', 'd', 'k')

-- three A* searches through the real AStarSearch
local dst = e('stonehearth:resources:wood:oak_log', 42); dst.loc = P(20, 0, 20)
local path = { get_destination = function() return dst end, get_path_length = function() return 30 end }
local s1 = AStar(hearthling, HERE); clock = 10.000; s1:add_destination(dst, function() end); local pf1 = last_astar
clock = 10.020; pf1.solved(path)                 -- solved after 20 ms
local s2 = AStar(golem, AHEAD); clock = 11.000; s2:add_destination(dst, function() end, function() end); local pf2 = last_astar
clock = 11.300; pf2.exhausted()                  -- exhausted after 300 ms
local cb = function() end
local s3 = AStar(golem, AHEAD); s3:add_destination(dst, cb); s3:remove_destination(42, cb)   -- stopped before a result
local s4 = AStar(golem, AHEAD); clock = 30.000; s4:add_destination(dst, function() end, function() end)
clock = 30.200; last_astar.exhausted()            -- the golem fails on the same log again, 19 s later: a repeat
local s5 = AStar(golem, HERE); clock = 40.000; s5:add_destination(dst, function() end, function() end)
clock = 40.020; last_astar.solved(path)           -- then reaches it from where it stands

intervals[1]()
-- second period starts from zero
for i = 1, 7 do _radiant.sim.create_direct_path_finder(sheep) end
intervals[1]()
for _, l in ipairs(log) do print(l) end

local failed = 0
local function check(cond, msg) print((cond and 'ok:   ' or 'FAIL: ') .. msg); if not cond then failed = failed + 1 end end
check(find('astar outcomes: patched'), 'A* patch applied')
check(find('direct 90: stonehearth:animals:sheep 70, stonehearth:male_1 20'), 'direct searches by entity')
check(find('astar searches 5: solved 2 (avg 20 ms), exhausted 2 (avg 250 ms), stopped before a result 1'), 'A* outcomes and times')
check(find('search start: exhausted 0 at the requester / 2 ahead of it, 0 standable / 2 not / 0 unknown; solved 2 / 0, 2 / 0 / 0'), 'search start stats')
check(find('solved within 60s after the same requester failed on the same destination: 1 (1 from a start more than 2 blocks away)'), 'recovered after failure')
check(find('most exhausted: stonehearth_ace:golem 2'), 'exhausted by requester')
check(find('requester stonehearth_ace:golem: exhausted 2, solved 1 (67% failed); failed from 1 different 16-block areas, last from (10,0,0)'), 'per-requester outcome')
check(find('solved 2 / 0 / 0 / 0 / 0 / 0; exhausted 2 / 0 / 0 / 0 / 0 / 0; solved path length avg 30, max 30'), 'distance buckets and path length')
check(find('failing destination #42 stonehearth:resources:wood:oak_log x2: at (20,0,20), on the ground; own spot standable yes, standable neighbours 8/24; last asked by stonehearth_ace:golem from 22 blocks; failed for 1 requesters: stonehearth_ace:golem 2; solved by anyone 2'), 'failing destination described')
check(find('within 60s of the same requester failing on the same destination: 1 of 2'), 'repeat failures counted')
check(find('most exhausted destinations: stonehearth:resources:wood:oak_log 2'), 'exhausted by destination')
check(find('topology at start: exhausted 2 not connected / 0 connected / 0 unknown; solved 1 not connected / 1 connected / 0 unknown'), 'outcome x topology')
check(find('direct 7: stonehearth:animals:sheep 7'), 'second period counts again')
check(find('astar searches 0: solved 0'), 'A* outcome counters reset')
print(failed == 0 and 'PASS' or ('FAILED ' .. failed))
return failed
