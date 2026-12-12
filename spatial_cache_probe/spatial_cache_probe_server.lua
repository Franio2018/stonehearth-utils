-- Spatial Cache Probe: diagnostics only, changes no game state.
--
-- Every spatial cache the engine creates (_radiant.sim.create_spatial_cache)
-- gets its own filler job that is notified of every move of every mob and
-- queues each change. Nothing ever destroys a cache (the engine has no
-- destroy_spatial_cache any more, and AiService returns a no-op destructor),
-- so a caller that passes a new filter function each time leaks a cache per
-- call, in memory and in CPU time per move. WPR measured about 4 new caches
-- per second (2317 in 10 minutes) on a grown town.
--
-- This counts new caches by the caller's description and logs, every
-- REPORT_MINUTES, the total and the descriptions that created the most:
--    [spatial_cache_probe] t=10m caches=2412 (+2290 in 10m) top: 'ifc find_reachable...' 1840, ...
-- A description that keeps growing names the caller to fix.

local REPORT_MINUTES = 5
local TOP = 12
local MAX_DESC = 80

spatial_cache_probe = {}

local total, since_report = 0, 0
local by_desc = {}          -- description -> count (all time)
local by_desc_recent = {}   -- description -> count (since last report)
local key_types = {}        -- type(filter_key) -> count

local function write(format, ...)
   radiant.log.write('spatial_cache_probe', 0, '[spatial_cache_probe] ' .. format, ...)
end

local function short(s)
   s = tostring(s or '?'):gsub('%s+', ' ')
   -- entity ids and table addresses make every description unique; fold them
   s = s:gsub('0x%x+', '#'):gsub('%d+', '#')
   if #s > MAX_DESC then
      s = s:sub(1, MAX_DESC)
   end
   return s
end

local function wrap()
   local sim = _radiant and _radiant.sim
   local original = sim and sim.create_spatial_cache
   if type(original) ~= 'function' then
      write('_radiant.sim.create_spatial_cache not found, nothing to count')
      return false
   end
   local ok, err = pcall(function()
         sim.create_spatial_cache = function(filter_fn, filter_key, description, ...)
               total = total + 1
               since_report = since_report + 1
               local d = short(description)
               by_desc[d] = (by_desc[d] or 0) + 1
               by_desc_recent[d] = (by_desc_recent[d] or 0) + 1
               local kt = type(filter_key)
               key_types[kt] = (key_types[kt] or 0) + 1
               return original(filter_fn, filter_key, description, ...)
            end
      end)
   if not ok then
      write('could not wrap create_spatial_cache: %s', tostring(err))
      return false
   end
   return true
end

local function top_of(map)
   local list = {}
   for desc, n in pairs(map) do
      list[#list + 1] = { desc = desc, n = n }
   end
   table.sort(list, function(a, b) return a.n > b.n end)
   local parts = {}
   for i = 1, math.min(TOP, #list) do
      parts[#parts + 1] = string.format("'%s' %d", list[i].desc, list[i].n)
   end
   return table.concat(parts, ', ')
end

local wrapped = wrap()

radiant.events.listen(spatial_cache_probe, 'radiant:init', function()
      if not wrapped then
         wrapped = wrap()
      end
      local started = _host:get_realtime()
      write('started (wrapped=%s), report every %dm', tostring(wrapped), REPORT_MINUTES)
      radiant.set_realtime_interval('spatial_cache_probe report', REPORT_MINUTES * 60 * 1000, function()
            local ok, err = pcall(function()
                  local kt = {}
                  for t, n in pairs(key_types) do
                     kt[#kt + 1] = t .. '=' .. n
                  end
                  write('t=%dm caches=%d (+%d in %dm) key types: %s',
                        math.floor((_host:get_realtime() - started) / 60), total, since_report, REPORT_MINUTES,
                        table.concat(kt, ' '))
                  write('  last %dm top: %s', REPORT_MINUTES, top_of(by_desc_recent))
                  write('  all time top: %s', top_of(by_desc))
               end)
            if not ok then
               write('report failed: %s', tostring(err))
            end
            since_report = 0
            by_desc_recent = {}
         end)
   end)

return spatial_cache_probe
