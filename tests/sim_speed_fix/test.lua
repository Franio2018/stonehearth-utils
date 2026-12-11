-- sim_speed_fix farm sunlight patch on a stub field, Lua 5.1, no debug library. Global: MOD_FILE.
debug = nil
local HOUR = 3600
local now, log, inits, intervals = 0, {}, {}, {}
local real_checks = 0
local FarmerField = {}
FarmerField.__index = FarmerField
function FarmerField:_check_sky_visibility()   -- stands in for ACE's ray casts
   real_checks = real_checks + 1
   self._sky_visibility = 0.9
end
stonehearth = { calendar = {
   get_elapsed_time = function() return now end,
   parse_duration = function(_, s) assert(s == '1d') return 24 * HOUR end } }
radiant = {
   log = { write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end },
   events = { listen = function(_, ev, fn) inits[#inits + 1] = fn end },
   set_realtime_interval = function(_, _, fn) intervals[#intervals + 1] = fn end,
   mods = { require = function(p) assert(p == 'stonehearth.components.farmer_field.farmer_field_component') return FarmerField end },
}
local function run(patched)
   real_checks = 0; now = 0
   if patched then assert(loadfile(MOD_FILE))(); for _, f in ipairs(inits) do f() end end
   local fields = {}
   for i = 1, 30 do fields[i] = setmetatable({}, FarmerField); fields[i]:_check_sky_visibility() end   -- activation
   for t = 3 * HOUR, 72 * HOUR, 3 * HOUR do   -- SUNLIGHT_CHECK_FREQUENCY 3h, three game days
      now = t
      for _, f in ipairs(fields) do f:_check_sky_visibility() end
   end
   return real_checks
end
local before = run(false)
local after = run(true)
for _, l in ipairs(log) do print(l) end
intervals[1]()
print(log[#log])
local ok = before == 30 * 25 and after == 30 * 4 and log[1]:find('farm sunlight: patched', 1, true) and log[#log]:find('farm sky checks run 120, skipped 630', 1, true)
print(string.format('30 fields, 3 game days: ray-cast checks %d without the patch, %d with it -> %s', before, after, ok and 'PASS' or 'FAIL'))
return ok and 0 or 1
