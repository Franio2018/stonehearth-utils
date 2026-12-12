-- astar_retry_fix on stubs plus the game's own AStarSearch and PathFinderComponent
-- (Lua 5.1, no debug library). Globals: MOD_FILE, ASTAR_FILE, PATHFINDER_FILE.
debug = nil
local log, inits, intervals, timers = {}, {}, {}, {}
local clock = 100
local engine_searches = 0
_host = { get_realtime = function() return clock end }

local Point3 = {}
Point3.__index = Point3
Point3.__tostring = function(p) return string.format('(%d,%d,%d)', p.x, p.y, p.z) end
local function P(x, y, z) return setmetatable({ x = x, y = y, z = z }, Point3) end

-- engine A*: hands its callbacks to the test
local last_pf
local function astar_factory(entity)
   engine_searches = engine_searches + 1
   local pf = { entity = entity, dests = 0 }
   function pf:set_source() return self end
   function pf:set_solved_cb(cb) self.solved = cb return self end
   function pf:set_search_exhausted_cb(cb) self.exhausted = cb return self end
   function pf:set_is_managed() return self end
   function pf:add_destination() self.dests = self.dests + 1 return self.dests end
   function pf:remove_destination() end
   function pf:start() end
   function pf:destroy() self.destroyed = true end
   function pf:get_id() return engine_searches end
   function pf:get_name() return 'astar' end
   last_pf = pf
   return pf
end
_radiant = { sim = { create_astar_path_finder = astar_factory }, csg = { Point3 = Point3 } }

local entities = {}
local RADIANT_CLASS_MT = {}
function RADIANT_CLASS_MT:__call(...) local o = setmetatable({}, self); if o.__init then o:__init(...) end; return o end
local modules = {}
radiant = {
   class = function() local c = {}; c.__index = c; return setmetatable(c, RADIANT_CLASS_MT) end,
   mixin = function(c, m) for k, v in pairs(m) do c[k] = v end end,
   lib = { Destructor = {} },
   util = { get_config = function(_, default) return default end },
   log = {
      write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end,
      create_logger = function()
         local l = {}
         return setmetatable(l, { __index = function() return function() return l end end })
      end,
   },
   events = { listen = function(_, ev, fn) inits[#inits + 1] = fn end },
   set_realtime_interval = function(_, _, fn) intervals[#intervals + 1] = fn end,
   set_realtime_timer = function(_, ms, fn)
      local t = { due = clock + ms / 1000, fn = fn }
      function t:destroy() self.dead = true end
      timers[#timers + 1] = t
      return t
   end,
   entities = {
      get_entity = function(id) return entities[id] end,
      get_world_grid_location = function(e) return e.loc end,
   },
   mods = { require = function(p) return assert(modules[p], p) end },
}
local real_require = require
require = function(name)
   if name == 'components.pathfinder.astar_search' then return modules['stonehearth.components.pathfinder.astar_search'] end
   if name == 'components.pathfinder.bfs_search' or name == 'components.pathfinder.ipf_search' then return {} end
   return real_require(name)
end
modules['stonehearth.components.pathfinder.astar_search'] = assert(loadfile(ASTAR_FILE))()
local PathFinder = assert(loadfile(PATHFINDER_FILE))()
modules['stonehearth.components.pathfinder.pathfinder_component'] = PathFinder

local function entity(id, uri, loc)
   local e = { id = id, uri = uri, loc = loc }
   function e:get_id() return self.id end
   function e:get_uri() return self.uri end
   function e:is_valid() return true end
   entities[id] = e
   return e
end
local function run_timers(until_t)
   clock = until_t
   for _, t in ipairs(timers) do
      if not t.dead and not t.fired and t.due <= clock then t.fired = true; t.fn() end
   end
end
local function find(text) for _, l in ipairs(log) do if l:find(text, 1, true) then return l end end end

assert(loadfile(MOD_FILE))()
for _, f in ipairs(inits) do f() end

local citizen = entity(1, 'stonehearth:male_1', P(0, 0, 0))
local candle = entity(42, 'bone_candle_holder_iconic', P(10, 5, 10))
local pfc = PathFinder(); pfc._entity = citizen

-- what callers do: on exhausted, count it and destroy the search handle
local exhausted_calls, solved_calls = 0, 0
local function request(from, item)
   local handle
   handle = pfc:find_path_to_entity(from, item, function() solved_calls = solved_calls + 1; handle:destroy() end,
      function() exhausted_calls = exhausted_calls + 1; handle:destroy() end)
   return handle
end

local failed = 0
local function check(cond, msg) print((cond and 'ok:   ' or 'FAIL: ') .. msg); if not cond then failed = failed + 1 end end

check(find('started (active), retry window 20 s'), 'patched')

-- 1. a real search that fails after 300 ms
request(P(0, 0, 0), candle)
check(engine_searches == 1, 'first search goes to the engine')
clock = 100.3; last_pf.exhausted()
check(exhausted_calls == 1 and last_pf.destroyed, 'caller told, engine search destroyed')

-- 2. same start, same destination, 5 s later: no engine search, told after 300 ms
clock = 105
local h = request(P(0, 0, 0), candle)
check(engine_searches == 1, 'repeat is not sent to the engine')
check(exhausted_calls == 1, 'repeat is not answered synchronously')
check(h:get_progress():find('skipped', 1, true) ~= nil, 'handle reports the skip')
run_timers(105.2)
check(exhausted_calls == 1, 'not before the original search time')
run_timers(105.31)
check(exhausted_calls == 2, 'exhausted after the original search time')

-- 3. a skipped search destroyed before its answer: no callback
clock = 106
local h2 = request(P(1, 0, 0), candle)          -- moved one block: still the same search
h2:destroy()
run_timers(107)
check(engine_searches == 1 and exhausted_calls == 2, 'destroyed skip stays silent')

-- 4. requester moved away: real search
clock = 108
request(P(5, 0, 0), candle)
check(engine_searches == 2, 'moved requester searches again')
last_pf.exhausted()                               -- fails again from the new start, recorded there

-- 5. destination moved: real search; it solves, which clears the entry
clock = 109
candle.loc = P(11, 5, 10)
request(P(5, 0, 0), candle)
check(engine_searches == 3, 'moved destination searches again')
last_pf.solved({ get_destination = function() return candle end })
check(solved_calls == 1, 'solved path delivered')
clock = 110
request(P(5, 0, 0), candle)
check(engine_searches == 4, 'solved search cleared the failure')
last_pf.exhausted()                               -- recorded at t=110 from (5,0,0)

-- 6. after the retry window: real search
clock = 131
request(P(5, 0, 0), candle)
check(engine_searches == 5, 'expired failure searches again')
last_pf.exhausted()

intervals[1]()
for _, l in ipairs(log) do print(l) end
check(find('skipped 2 repeated A* searches; recorded 4 failures, 1 cleared by a later path; not skipped because the requester moved 1, the destination moved 1'), 'report counts')
intervals[1]()
check(find('skipped 0 repeated A* searches; recorded 0 failures'), 'report resets')
print(failed == 0 and 'PASS' or ('FAILED ' .. failed))
return failed
