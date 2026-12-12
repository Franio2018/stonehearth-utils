-- Idle Probe: diagnostics only, changes no game state.
--
-- How much of their time citizens spend standing around. Every SAMPLE_SECONDS
-- (real time) it reads each citizen's current AI status (the text the citizen
-- manager shows) and every REPORT_MINUTES it logs:
--    [idle_probe] last 5m: 30 citizens, 1800 samples: idle-like 22.4% (idle 15.0, confused 4.1, wander 3.3), sleeping 18.0%, working 59.6%
--    [idle_probe]   statuses: sleep_in_bed 18.0% | restock 12.1% | idle 15.0% | ...
--    [idle_probe]   most idle: Tippy Oppen 63% | Nia Winset 51% | ...
-- "idle-like" is any status whose key contains idle, confused or wander, or no
-- status at all. Sleeping is counted apart, since it is not wasted time.

local SAMPLE_SECONDS = 5
local REPORT_MINUTES = 5
local TOP = 12
local IDLE_WORDS = { 'idle', 'confused', 'wander' }

idle_probe = {}

local samples, by_status, by_citizen = 0, {}, {}

local function write(format, ...)
   radiant.log.write('idle_probe', 0, '[idle_probe] ' .. format, ...)
end

local function short(key)
   key = tostring(key or '')
   return key:match('status_text%.(.+)$') or key:match('([^:]+)$') or key
end

local function is_idle(key)
   if not key or key == '' then
      return true
   end
   for _, w in ipairs(IDLE_WORDS) do
      if key:find(w, 1, true) then
         return true
      end
   end
   return false
end

local function is_sleep(key)
   return key and key:find('sleep', 1, true) ~= nil
end

local function citizen_name(entity)
   local ok, name = pcall(radiant.entities.get_custom_name, entity)
   if not ok or not name or name == '' then
      return tostring(entity)
   end
   return name
end

local function sample()
   for player_id in pairs(stonehearth.population:get_non_npc_populations()) do
      local town = stonehearth.town:get_town(player_id)
      if town then
         for _, entity in town:get_citizens():each() do
            if entity and entity:is_valid() then
               local ai = entity:get_component('stonehearth:ai')
               local key = ai and ai._sv and ai._sv.status_text_key or ''
               local name = citizen_name(entity)
               local c = by_citizen[name]
               if not c then
                  c = { n = 0, idle = 0, idle_keys = {} }
                  by_citizen[name] = c
               end
               c.n = c.n + 1
               local s = short(key)
               if is_idle(key) then
                  c.idle = c.idle + 1
                  c.idle_keys[s] = (c.idle_keys[s] or 0) + 1
               end
               local okj, job = pcall(function() return entity:get_component('stonehearth:job'):get_job_uri() end)
               if okj and job then
                  c.job = job:match('([^:]+)$') or job
               end
               by_status[s] = (by_status[s] or 0) + 1
               samples = samples + 1
            end
         end
      end
   end
end

local function pct(n, total)
   return total > 0 and 100 * n / total or 0
end

local function report()
   local idle, sleep = 0, 0
   local idle_parts, status_list = {}, {}
   for s, n in pairs(by_status) do
      status_list[#status_list + 1] = { s = s, n = n }
      if is_idle(s) then
         idle = idle + n
         idle_parts[#idle_parts + 1] = string.format('%s %.1f', s == '' and '(none)' or s, pct(n, samples))
      elseif is_sleep(s) then
         sleep = sleep + n
      end
   end
   table.sort(status_list, function(a, b) return a.n > b.n end)
   local citizens = 0
   local citizen_list = {}
   for name, c in pairs(by_citizen) do
      citizens = citizens + 1
      local top_key, top_n = nil, 0
      for k, n in pairs(c.idle_keys) do
         if n > top_n then
            top_key, top_n = k, n
         end
      end
      citizen_list[#citizen_list + 1] = { name = name, p = pct(c.idle, c.n), job = c.job, key = top_key }
   end
   table.sort(citizen_list, function(a, b) return a.p > b.p end)

   write('last %dm: %d citizens, %d samples: idle-like %.1f%% (%s), sleeping %.1f%%, working %.1f%%',
         REPORT_MINUTES, citizens, samples, pct(idle, samples), table.concat(idle_parts, ', '),
         pct(sleep, samples), pct(samples - idle - sleep, samples))
   local parts = {}
   for i = 1, math.min(TOP, #status_list) do
      parts[#parts + 1] = string.format('%s %.1f%%', status_list[i].s == '' and '(none)' or status_list[i].s,
                                        pct(status_list[i].n, samples))
   end
   write('  statuses: %s', table.concat(parts, ' | '))
   parts = {}
   for i = 1, math.min(8, #citizen_list) do
      local c = citizen_list[i]
      if c.p > 0 then
         parts[#parts + 1] = string.format('%s %.0f%% (%s; %s)', c.name, c.p, c.job or '?', c.key == '' and '(none)' or (c.key or '-'))
      else
         parts[#parts + 1] = string.format('%s %.0f%%', c.name, c.p)
      end
   end
   write('  most idle: %s', table.concat(parts, ' | '))
   samples, by_status, by_citizen = 0, {}, {}
end

radiant.events.listen(idle_probe, 'radiant:init', function()
      write('started: sample every %ds, report every %dm', SAMPLE_SECONDS, REPORT_MINUTES)
      radiant.set_realtime_interval('idle_probe sample', SAMPLE_SECONDS * 1000, function()
            local ok, err = pcall(sample)
            if not ok then
               write('sample failed: %s', tostring(err))
            end
         end)
      radiant.set_realtime_interval('idle_probe report', REPORT_MINUTES * 60 * 1000, function()
            local ok, err = pcall(report)
            if not ok then
               write('report failed: %s', tostring(err))
            end
         end)
   end)

return idle_probe
