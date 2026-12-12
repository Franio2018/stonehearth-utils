-- idle_probe on stubs, Lua 5.1, no debug library. Global: MOD_FILE.
debug = nil
local log, inits, ivs = {}, {}, {}
local function citizen(name, key)
   local ai = { _sv = { status_text_key = key } }
   return { name = name, ai = ai, is_valid = function() return true end,
            get_component = function(self, n)
               if n == 'stonehearth:ai' then return self.ai end
               if n == 'stonehearth:job' and self.job then
                  local job = self.job
                  return { get_job_uri = function() return job end }
               end
            end }
end
local a = citizen('Tippy', 'stonehearth:ai.actions.status_text.idle')
local b = citizen('Nia', 'stonehearth:ai.actions.status_text.sleep_in_bed')
local c = citizen('Cecil', 'stonehearth:ai.actions.status_text.restock')
a.job = 'stonehearth:jobs:carpenter'
local list = { [1] = a, [2] = b, [3] = c }
stonehearth = {
   population = { get_non_npc_populations = function() return { player_1 = true } end },
   town = { get_town = function() return { get_citizens = function()
      return { each = function() return next, list, nil end } end } end },
}
radiant = {
   log = { write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end },
   events = { listen = function(_, ev, fn) inits[#inits + 1] = fn end },
   set_realtime_interval = function(name, _, fn) ivs[name] = fn end,
   entities = { get_custom_name = function(e) return e.name end },
}
assert(loadfile(MOD_FILE))()
for _, f in ipairs(inits) do f() end
for i = 1, 6 do ivs['idle_probe sample']() end
c.ai._sv.status_text_key = 'stonehearth:ai.actions.status_text.confused'
for i = 1, 2 do ivs['idle_probe sample']() end
ivs['idle_probe report']()
for _, l in ipairs(log) do print(l) end
local all = table.concat(log, '\n')
-- 24 samples: Tippy idle 8, Nia sleep 8, Cecil restock 6 + confused 2 -> idle-like 10/24 = 41.7%, sleeping 33.3%, working 25.0%
local ok = all:find('3 citizens, 24 samples: idle-like 41.7%', 1, true) and all:find('sleeping 33.3%, working 25.0%', 1, true)
   and all:find('most idle: Tippy 100% (carpenter; idle)', 1, true) and all:find('Cecil 25% (?; confused)', 1, true)
print(ok and 'PASS' or 'FAIL')
return ok and 0 or 1
