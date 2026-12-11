-- path_probe on stubs, Lua 5.1, no debug library. Global: MOD_FILE.
debug = nil
local log, inits, intervals, made = {}, {}, {}, 0
local function factory() return function(entity, ...) made = made + 1; return { entity = entity } end end
_radiant = { sim = { create_astar_path_finder = factory(), create_direct_path_finder = factory(), create_item_finder = factory() } }
radiant = {
   log = { write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end },
   events = { listen = function(_, ev, fn) inits[#inits + 1] = fn end },
   set_realtime_interval = function(_, _, fn) intervals[#intervals + 1] = fn end,
}
local function e(uri) return { get_uri = function() return uri end } end
assert(loadfile(MOD_FILE))()
for _, f in ipairs(inits) do f() end
local sheep, hearthling = e('stonehearth:animals:sheep'), e('stonehearth:male_1')
for i = 1, 70 do _radiant.sim.create_direct_path_finder(sheep) end
for i = 1, 20 do _radiant.sim.create_direct_path_finder(hearthling) end
for i = 1, 5 do _radiant.sim.create_astar_path_finder(hearthling, 'desc') end
local r = _radiant.sim.create_item_finder(hearthling, 'ifc', 'd', 'k')
intervals[1]()
-- second period: counts must start from zero and still be collected
for i = 1, 7 do _radiant.sim.create_direct_path_finder(sheep) end
intervals[1]()
for _, l in ipairs(log) do print(l) end
local all = table.concat(log, '\n')
local ok = made == 103 and r.entity == hearthling
   and all:find('direct 90: stonehearth:animals:sheep 70, stonehearth:male_1 20', 1, true)
   and all:find('astar 5: stonehearth:male_1 5', 1, true) and all:find('item_finder 1: stonehearth:male_1 1', 1, true)
   and log[#log - 1]:find('direct 7: stonehearth:animals:sheep 7', 1, true) and log[#log - 2]:find('astar 0:', 1, true)
print(ok and 'PASS' or 'FAIL')
return ok and 0 or 1
