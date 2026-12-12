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
_radiant = { sim = { create_astar_path_finder = astar_factory, create_direct_path_finder = factory(), create_item_finder = factory(),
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
   entities = { get_custom_name = function(e) return e.name end },
}
AStar = assert(loadfile(ASTAR_FILE))()

local function e(uri, id, name) return { uri = uri, name = name, get_uri = function() return uri end, get_id = function() return id or 1 end } end
local function find(text) for _, l in ipairs(log) do if l:find(text, 1, true) then return l end end end

assert(loadfile(MOD_FILE))()
for _, f in ipairs(inits) do f() end

-- factory counting
local sheep, hearthling, golem = e('stonehearth:animals:sheep'), e('stonehearth:male_1', 1, 'Lane Killian'), e('stonehearth_ace:golem')
for i = 1, 70 do _radiant.sim.create_direct_path_finder(sheep) end
for i = 1, 20 do _radiant.sim.create_direct_path_finder(hearthling) end
_radiant.sim.create_item_finder(hearthling, 'ifc', 'd', 'k')

-- three A* searches through the real AStarSearch
local dst = e('stonehearth:resources:wood:oak_log', 42)
local path = { get_destination = function() return dst end }
local s1 = AStar(hearthling, 'loc'); clock = 10.000; s1:add_destination(dst, function() end); local pf1 = last_astar
clock = 10.020; pf1.solved(path)                 -- solved after 20 ms
local s2 = AStar(golem, 'loc'); clock = 11.000; s2:add_destination(dst, function() end, function() end); local pf2 = last_astar
clock = 11.300; pf2.exhausted()                  -- exhausted after 300 ms
local cb = function() end
local s3 = AStar(golem, 'loc'); s3:add_destination(dst, cb); s3:remove_destination(42, cb)   -- stopped before a result
local s4 = AStar(golem, 'loc'); clock = 30.000; s4:add_destination(dst, function() end, function() end)
clock = 30.200; last_astar.exhausted()            -- the golem fails on the same log again, 19 s later: a repeat

intervals[1]()
-- second period starts from zero
for i = 1, 7 do _radiant.sim.create_direct_path_finder(sheep) end
intervals[1]()
for _, l in ipairs(log) do print(l) end

local failed = 0
local function check(cond, msg) print((cond and 'ok:   ' or 'FAIL: ') .. msg); if not cond then failed = failed + 1 end end
check(find('astar outcomes: patched'), 'A* patch applied')
check(find('direct 90: stonehearth:animals:sheep 70, stonehearth:male_1 20'), 'direct searches by entity')
check(find('astar searches 4: solved 1 (avg 20 ms), exhausted 2 (avg 250 ms), stopped before a result 1'), 'A* outcomes and times')
check(find('most exhausted: stonehearth_ace:golem 2'), 'exhausted by requester')
check(find('within 60s of the same requester failing on the same destination: 1 of 2'), 'repeat failures counted')
check(find('most exhausted destinations: stonehearth:resources:wood:oak_log 2'), 'exhausted by destination')
check(find('topology at start: exhausted 2 not connected / 0 connected / 0 unknown; solved 0 not connected / 1 connected / 0 unknown'), 'outcome x topology')
check(find('direct 7: stonehearth:animals:sheep 7'), 'second period counts again')
check(find('astar searches 0: solved 0'), 'A* outcome counters reset')
print(failed == 0 and 'PASS' or ('FAILED ' .. failed))
return failed
