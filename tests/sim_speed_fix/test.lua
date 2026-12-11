-- sim_speed_fix farm sunlight patch on a stub field, Lua 5.1, no debug library. Global: MOD_FILE.
-- Covers the patch landing at radiant:init, after ACE's required_loaded event
-- (the order seen in game), via the 30 s fallback, and never (vanilla).
debug = nil
local HOUR = 3600
local now, real_checks = 0, 0
local log, listeners, timers, intervals

local function fresh(with_method)
   local FarmerField = {}
   FarmerField.__index = FarmerField
   local function ace_method(self)   -- stands in for ACE's ray casts
      real_checks = real_checks + 1
      self._sky_visibility = 0.9
   end
   if with_method then FarmerField._check_sky_visibility = ace_method end
   log, listeners, timers, intervals = {}, {}, {}, {}
   stonehearth = { calendar = {
      get_elapsed_time = function() return now end,
      parse_duration = function(_, s) assert(s == '1d') return 24 * HOUR end } }
   radiant = {
      log = { write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end },
      events = { listen = function(_, ev, fn) listeners[ev] = fn end },
      set_realtime_interval = function(_, _, fn) intervals[#intervals + 1] = fn end,
      set_realtime_timer = function(_, _, fn) timers[#timers + 1] = fn end,
      mods = { require = function(p) assert(p == 'stonehearth.components.farmer_field.farmer_field_component') return FarmerField end },
   }
   assert(loadfile(MOD_FILE))()
   return FarmerField, function() FarmerField._check_sky_visibility = ace_method end
end

local function simulate(FarmerField)
   real_checks = 0; now = 0
   local fields = {}
   for i = 1, 30 do fields[i] = setmetatable({}, FarmerField); fields[i]:_check_sky_visibility() end
   for t = 3 * HOUR, 72 * HOUR, 3 * HOUR do
      now = t
      for _, f in ipairs(fields) do f:_check_sky_visibility() end
   end
   return real_checks
end

local failed = 0
local function check(cond, msg) print((cond and 'ok:   ' or 'FAIL: ') .. msg); if not cond then failed = failed + 1 end end
local function has(text) for _, l in ipairs(log) do if l:find(text, 1, true) then return true end end return false end

-- baseline: no mod effect (method present, mod never initialised)
local F0 = fresh(true)
check(simulate(F0) == 750, 'without the patch: 750 ray-cast checks (30 fields, 3 game days)')

-- a) ACE patched before radiant:init
local F1 = fresh(true)
listeners['radiant:init']()
check(has('farm sunlight: patched') and simulate(F1) == 120, 'patched at radiant:init: 120 checks')

-- b) the game's order: radiant:init first, ACE event later
local F2, ace_patch2 = fresh(false)
listeners['radiant:init']()
check(has('not patched yet'), 'radiant:init before ACE: "not patched yet" logged')
ace_patch2()
listeners['stonehearth_ace:server:required_loaded']()
check(has('farm sunlight: patched') and simulate(F2) == 120, 'patched on ACE required_loaded: 120 checks')
timers[1]()   -- the fallback must not patch twice
local n = 0; for _, l in ipairs(log) do if l:find('farm sunlight: patched', 1, true) then n = n + 1 end end
check(n == 1 and simulate(F2) == 120, 'fallback after an applied patch does nothing (patched lines: ' .. n .. ')')

-- c) ACE event missed: the 30 s fallback patches
local F3, ace_patch3 = fresh(false)
listeners['radiant:init']()
ace_patch3()
timers[1]()
check(has('farm sunlight: patched') and simulate(F3) == 120, 'patched by the 30 s fallback: 120 checks')

-- d) vanilla (no ACE method ever): nothing patched, no error
local F4 = fresh(false)
listeners['radiant:init'](); timers[1]()
check(has('not patched yet') and not has('farm sunlight: patched'), 'vanilla: left alone')

intervals[1]()
print(failed == 0 and 'PASS' or ('FAILED ' .. failed))
return failed
