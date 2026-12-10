-- Leak Probe: server diagnostics only, changes no game state.
--
-- Counts things that can hold native (C++) memory and records the file:line
-- that created each one, so a count that grows with the process memory points
-- straight at the code responsible:
--    traces     trace objects returned by engine methods (:trace, :trace_data,
--               :trace_region, ...). Same class of leak as the UI trace leak.
--    listeners  radiant.events.listen / listen_once handles.
--    entities   entities created through _radiant.sim.create_entity since the
--               mod loaded, by the code that created them.
--
-- Every REPORT_MINUTES (after a full Lua collection):
--    [leak_probe] traces live 4210 (+120), made 9800: stonehearth/ai/x.lua:40 300 (+80) | ...
--    [leak_probe] listeners live ...
--    [leak_probe] entities live 1500 (+40), made 300, gone 260: ...
--    [probe_metrics] leak traces_live=4210 traces_made=9800 ... trace@stonehearth/ai/x.lua:40=300 ...
-- and on every game speed change:
--    [probe_metrics] speed speed=0
--
-- "live" for traces and listeners means Lua still holds the handle (weak table,
-- counting never keeps one alive). A handle Lua still holds but whose owner is
-- long gone is the leak to look for.
--
-- Options (user_settings.json, "mods": { "leak_probe": { ... } }):
--    hook_traces   false skips wrapping engine trace methods (default true)

local REPORT_MINUTES = 10
local FIRST_REPORT_MINUTES = 7    -- offset from sim_probe's 10 min collection
local TOP = 8
local METRIC_SITES = 15           -- per-site counters written to the metrics line

local TRACE_METHODS = {
   'trace', 'trace_data', 'trace_parent', 'trace_region', 'trace_player_id', 'trace_contents',
   'trace_transform', 'trace_children', 'trace_components', 'trace_reserved', 'trace_object',
   'trace_changes', 'trace_lua_components', 'trace_stacks', 'trace_gold', 'trace_building',
   'trace_interior_tiles', 'trace_water_tight_region_delta',
}

leak_probe = {}

local function now_s()
   return _host:get_realtime()
end

local function write(format, ...)
   radiant.log.write('leak_probe', 0, '[leak_probe] ' .. format, ...)
end

local function config(key, default)
   local ok, value = pcall(function() return _host:get_config('mods.leak_probe.' .. key) end)
   if not ok or value == nil then
      return default
   end
   return value
end

-- First stack frame (from level 3 up) outside the generic helpers, so a trace or
-- entity made through radiant.entities.* is charged to the code that asked for it.
local SKIP = { 'leak_probe', 'radiant/modules/', 'radiant/lib/', 'sim_probe' }

local function is_helper(src)
   for _, pattern in ipairs(SKIP) do
      if src:find(pattern, 1, true) then
         return true
      end
   end
   return false
end

local function creation_site()
   local fallback
   for level = 3, 12 do
      local info = debug.getinfo(level, 'Sl')
      if not info then
         break
      end
      local src = (info.short_src or '?'):gsub('\\', '/'):gsub('^.-mods/', '')
      if info.what ~= 'C' then
         local site = src .. ':' .. tostring(info.currentline or '?')
         if not is_helper(src) then
            return site
         end
         fallback = fallback or site
      end
   end
   return fallback or '?'
end

-- Weakly held handles grouped by creation site -----------------------------------

local function new_tracker(name)
   return {
      name = name,
      live = setmetatable({}, { __mode = 'k' }),
      made = 0,
      made_by_site = {},
      last_by_site = {},
      last_total = nil,
   }
end

local function remember(tracker, obj)
   if obj == nil or (type(obj) ~= 'userdata' and type(obj) ~= 'table') then
      return
   end
   local site = creation_site()
   tracker.live[obj] = site
   tracker.made = tracker.made + 1
   tracker.made_by_site[site] = (tracker.made_by_site[site] or 0) + 1
end

local function sorted_sites(by_site, last_by_site)
   local rows = {}
   for site, n in pairs(by_site) do
      table.insert(rows, { site = site, n = n, delta = n - (last_by_site[site] or 0) })
   end
   table.sort(rows, function(a, b)
         if a.delta ~= b.delta then
            return a.delta > b.delta
         end
         return a.n > b.n
      end)
   return rows
end

local function format_rows(rows)
   local parts = {}
   for i = 1, math.min(TOP, #rows) do
      local r = rows[i]
      table.insert(parts, string.format('%s %d (%+d)', r.site, r.n, r.delta))
   end
   return table.concat(parts, ' | ')
end

local function metric_parts(prefix, rows, metrics)
   -- the biggest live sites, so the analysis can follow each over the session
   local by_size = {}
   for _, r in ipairs(rows) do
      table.insert(by_size, r)
   end
   table.sort(by_size, function(a, b) return a.n > b.n end)
   for i = 1, math.min(METRIC_SITES, #by_size) do
      -- keys must stay one token for the analysis script
      local site = by_size[i].site:gsub('[^%w%._:/@%-]', '_')
      table.insert(metrics, string.format('%s@%s=%d', prefix, site, by_size[i].n))
   end
end

local function report_tracker(tracker, metrics)
   local by_site, total = {}, 0
   for _, site in pairs(tracker.live) do
      by_site[site] = (by_site[site] or 0) + 1
      total = total + 1
   end
   local rows = sorted_sites(by_site, tracker.last_by_site)
   write('%s live %d (%+d), made %d: %s', tracker.name, total, total - (tracker.last_total or total),
         tracker.made, format_rows(rows))

   local made_rows = sorted_sites(tracker.made_by_site, {})
   local parts = {}
   for i = 1, math.min(TOP, #made_rows) do
      table.insert(parts, string.format('%s %d', made_rows[i].site, made_rows[i].n))
   end
   write('%s made by site: %s', tracker.name, table.concat(parts, ' | '))

   table.insert(metrics, string.format('%s_live=%d', tracker.name, total))
   table.insert(metrics, string.format('%s_made=%d', tracker.name, tracker.made))
   metric_parts(tracker.name:sub(1, -2), rows, metrics)

   tracker.last_by_site, tracker.last_total = by_site, total
   tracker.made, tracker.made_by_site = 0, {}
end

-- Engine trace methods -------------------------------------------------------------

local traces = new_tracker('traces')
local trace_hooks = {}   -- 'Class.method' -> calls since the last report

-- Luabind classes are userdata whose methods can sometimes be replaced from Lua.
-- Every step is checked; a class that refuses is skipped and reported.
local function hook_class(class_name, cls, report)
   for _, method in ipairs(TRACE_METHODS) do
      local ok, original = pcall(function() return cls[method] end)
      if ok and original ~= nil and (type(original) == 'function' or type(original) == 'userdata') then
         local key = class_name .. '.' .. method
         local wrapper = function(self, ...)
            local trace = original(self, ...)
            trace_hooks[key] = (trace_hooks[key] or 0) + 1
            remember(traces, trace)
            return trace
         end
         local set_ok = pcall(function() cls[method] = wrapper end)
         local check_ok, now = pcall(function() return cls[method] end)
         if set_ok and check_ok and rawequal(now, wrapper) then
            trace_hooks[key] = 0
            table.insert(report.hooked, key)
         else
            -- put back whatever was there if the assignment half-worked
            pcall(function() cls[method] = original end)
            table.insert(report.refused, key)
         end
      end
   end
end

local function hook_traces()
   local report = { hooked = {}, refused = {} }
   for ns_name, ns in pairs(_radiant) do
      if type(ns) == 'table' then
         for class_name, cls in pairs(ns) do
            if type(cls) == 'userdata' or type(cls) == 'table' then
               local ok, err = pcall(hook_class, ns_name .. '.' .. tostring(class_name), cls, report)
               if not ok then
                  table.insert(report.refused, ns_name .. '.' .. tostring(class_name) .. ' (' .. tostring(err) .. ')')
               end
            end
         end
      end
   end
   write('trace hooks: %d installed, %d refused', #report.hooked, #report.refused)
   if #report.refused > 0 then
      write('trace hooks refused: %s', table.concat(report.refused, ', '))
   end
   return #report.hooked
end

-- Event listeners ------------------------------------------------------------------

local listeners = new_tracker('listeners')

local function hook_listeners()
   for _, name in ipairs({ 'listen', 'listen_once' }) do
      local original = radiant.events[name]
      radiant.events[name] = function(...)
         local listener = original(...)
         remember(listeners, listener)
         return listener
      end
   end
end

-- Entities ---------------------------------------------------------------------------

local entity_site = {}   -- id -> site, for entities created since load
local entities_made, last_entity_by_site, last_entity_total = 0, {}, nil

local function hook_entities()
   local create = _radiant.sim.create_entity
   _radiant.sim.create_entity = function(...)
      local entity = create(...)
      if entity then
         local ok, id = pcall(entity.get_id, entity)
         if ok and id then
            local uri_ok, uri = pcall(entity.get_uri, entity)
            entity_site[id] = creation_site() .. ' ' .. (uri_ok and tostring(uri) or '?')
            entities_made = entities_made + 1
         end
      end
      return entity
   end
end

local function report_entities(metrics)
   local alive = {}
   for _, entity in pairs(_radiant.sim.get_all_entities()) do
      local ok, id = pcall(entity.get_id, entity)
      if ok and id then
         alive[id] = true
      end
   end
   local by_site, total, gone = {}, 0, 0
   for id, site in pairs(entity_site) do
      if alive[id] then
         by_site[site] = (by_site[site] or 0) + 1
         total = total + 1
      else
         entity_site[id] = nil
         gone = gone + 1
      end
   end
   local rows = sorted_sites(by_site, last_entity_by_site)
   write('entities live %d (%+d), made %d, gone %d: %s', total, total - (last_entity_total or total),
         entities_made, gone, format_rows(rows))
   table.insert(metrics, string.format('entities_tracked=%d', total))
   table.insert(metrics, string.format('entities_made=%d', entities_made))
   table.insert(metrics, string.format('entities_gone=%d', gone))
   metric_parts('entity', rows, metrics)
   last_entity_by_site, last_entity_total = by_site, total
   entities_made = 0
end

-- Game speed (lets the analysis split memory growth into paused / running) --------

local function watch_speed()
   local service = stonehearth and stonehearth.game_speed
   if not service or service._leak_probe_watched then
      return service ~= nil
   end
   service._leak_probe_watched = true
   local set_game_speed = service.set_game_speed
   service.set_game_speed = function(self, speed, user_set)
      local result = set_game_speed(self, speed, user_set)
      write('speed %s (user=%s)', tostring(self:get_game_speed()), tostring(user_set))
      radiant.log.write('leak_probe', 0, '[probe_metrics] speed speed=%s', tostring(tonumber(self:get_game_speed()) or 0))
      return result
   end
   radiant.log.write('leak_probe', 0, '[probe_metrics] speed speed=%s', tostring(tonumber(service:get_game_speed()) or 0))
   return true
end

-- Report -------------------------------------------------------------------------------

local function report()
   local t0 = now_s()
   collectgarbage('collect')
   local gc_ms = math.floor((now_s() - t0) * 1000)
   write('t=%dm lua=%.1fMB (full gc %dms)', math.floor((now_s() - leak_probe._started) / 60),
         collectgarbage('count') / 1024, gc_ms)

   local metrics = { 'leak', string.format('lua_mb=%.1f', collectgarbage('count') / 1024) }
   local sections = {
      function() report_tracker(traces, metrics) end,
      function() report_tracker(listeners, metrics) end,
      function() report_entities(metrics) end,
   }
   for _, section in ipairs(sections) do
      local ok, err = pcall(section)
      if not ok then
         write('section failed: %s', tostring(err))
      end
   end

   if next(trace_hooks) then
      local calls = {}
      for key, n in pairs(trace_hooks) do
         calls[key] = n
         trace_hooks[key] = 0
      end
      local rows = sorted_sites(calls, {})
      local parts = {}
      for i = 1, math.min(TOP, #rows) do
         table.insert(parts, string.format('%s %d', rows[i].site, rows[i].n))
      end
      write('trace calls by method: %s', table.concat(parts, ' | '))
   end

   radiant.log.write('leak_probe', 0, '[probe_metrics] %s', table.concat(metrics, ' '))
end

-- Installed now, before the game's services and AI start creating things.
local hooked_traces = 0
if config('hook_traces', true) then
   local ok, result = pcall(hook_traces)
   if ok then
      hooked_traces = result
   else
      write('trace hooks failed: %s', tostring(result))
   end
end
local ok, err = pcall(hook_listeners)
if not ok then
   write('listener hooks failed: %s', tostring(err))
end
ok, err = pcall(hook_entities)
if not ok then
   write('entity hooks failed: %s', tostring(err))
end

radiant.events.listen(leak_probe, 'radiant:init', function()
      leak_probe._started = now_s()
      radiant.set_realtime_timer('leak_probe watch speed', 30 * 1000, function()
            if not watch_speed() then
               write('game speed service not found; paused time will not be marked')
            end
         end)
      local function run()
         local ok, err = pcall(report)
         if not ok then
            write('report failed: %s', tostring(err))
         end
      end
      radiant.set_realtime_timer('leak_probe first report', FIRST_REPORT_MINUTES * 60 * 1000, function()
            run()
            radiant.set_realtime_interval('leak_probe report', REPORT_MINUTES * 60 * 1000, run)
         end)
      write('started: report every %dm (first after %dm), %d trace methods hooked',
            REPORT_MINUTES, FIRST_REPORT_MINUTES, hooked_traces)
   end)

return leak_probe
