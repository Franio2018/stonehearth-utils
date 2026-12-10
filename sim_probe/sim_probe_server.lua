-- Sim Probe: server diagnostics only, changes no game state.
--
-- Every REPORT_MINUTES it writes a block to stonehearth.log that shows what the
-- simulation is carrying and where its time goes:
--    [sim_probe] t=25m speed=1 lua=512.3MB citizens=30 spins=812 frames=1450 searches=44 tasks=520
--    [sim_probe]   spins: Lane Killian 120 (stonehearth:ai.actions.status_text.confused) | ...
--    [sim_probe]   frames: Lane Killian 98 | ...
--    [sim_probe]   timers: realtime 1234/900 active, calendar 5678/3000 active
--    [sim_probe]   timer cost 4210ms: ai abort backoff 1200ms x340 | ...
--    [sim_probe]   gameloop cost 980ms: ...
--    [sim_probe]   tasks: stonehearth:task_groups:haul 300 | ...
--
-- Reading it: compare the blocks over a session; whatever grows along with the
-- lag is the suspect.
--    spins     AI main-loop restarts per citizen (pick a task, drop it, pick again)
--    frames    live AI execution frames per citizen (should stay roughly flat)
--    searches  live item searches (pathfinding for items) held by citizens
--    tasks     live tasks in the town's task groups
--    timers    timers queued (all/active); inactive ones wait in buckets until expiry
--    cost      time spent in non-persistent timer callbacks and game loop
--              listeners created after this mod loaded, by reason
--
-- Every LIVE_EVERY reports it also forces a full Lua collection and counts the
-- engine objects Lua still holds, to tell whether native memory grows with them:
--    [sim_probe]   live after gc (took 900ms): astar 120 (+40 made) | direct 3 (+9000 made) | ...
--    [sim_probe]   live astar by site: stonehearth/components/pathfinder/astar_search.lua:100 110 | ...
--    [sim_probe]   entities 25000 (+120): stonehearth:loot:gold 40 (+30) | ...
--    live      objects made through _radiant.sim since this mod loaded that Lua
--              still references (weak table, so counting never keeps one alive)
--    made      how many were created since the previous live report
--    by site   the file:line that created the live ones, for every kind that grows

local REPORT_MINUTES = 5
local LIVE_EVERY = 2      -- live counts every 2nd report (10 min); each costs a full gc
local TOP = 6

sim_probe = {}

local function now_s()
   return _host:get_realtime()
end

local function write(format, ...)
   radiant.log.write('sim_probe', 0, '[sim_probe] ' .. format, ...)
end

-- Raw reasons can carry entity ids; fold digits so one kind of timer is one row.
local function fold(reason)
   return (tostring(reason):gsub('%d+', '#'))
end

local function top_list(map, value_of, format_row)
   local rows = {}
   for key, entry in pairs(map) do
      table.insert(rows, { key = key, entry = entry, value = value_of(entry) })
   end
   table.sort(rows, function(a, b) return a.value > b.value end)
   local parts = {}
   for i = 1, math.min(TOP, #rows) do
      table.insert(parts, format_row(rows[i].key, rows[i].entry))
   end
   return table.concat(parts, ' | ')
end

-- Cost accounting --------------------------------------------------------------

local timer_cost, loop_cost = {}, {}

local function add_cost(stats, reason, dt)
   local entry = stats[reason]
   if not entry then
      entry = { ms = 0, n = 0 }
      stats[reason] = entry
   end
   entry.ms = entry.ms + dt * 1000
   entry.n = entry.n + 1
end

local function folded_report(stats, label)
   local folded, total = {}, 0
   for reason, entry in pairs(stats) do
      local key = fold(reason)
      local f = folded[key]
      if not f then
         f = { ms = 0, n = 0 }
         folded[key] = f
      end
      f.ms = f.ms + entry.ms
      f.n = f.n + entry.n
      total = total + entry.ms
   end
   write('  %s %dms: %s', label, math.floor(total),
         top_list(folded, function(e) return e.ms end,
                  function(k, e) return string.format('%s %dms x%d', k, math.floor(e.ms), e.n) end))
end

-- Game loop listeners registered from here on (services register theirs later).
local on_game_loop = radiant.on_game_loop
function radiant.on_game_loop(reason, cb)
   local reason_key = tostring(reason)
   -- Pass the result through: a listener unsubscribes by returning UNLISTEN.
   return on_game_loop(reason, function(...)
         local t0 = now_s()
         local result = cb(...)
         add_cost(loop_cost, reason_key, now_s() - t0)
         return result
      end)
end

-- Non-persistent timers only: persistent ones save their fn, so it can't be wrapped.
local patched_trackers = {}

local function patch_tracker(tracker)
   if patched_trackers[tracker] then
      return
   end
   patched_trackers[tracker] = true
   local set_timer = tracker.set_timer
   tracker.set_timer = function(self, reason, duration, fn, repeating, persistent)
      if not persistent and type(fn) == 'function' then
         local inner, reason_key = fn, tostring(reason)
         fn = function(...)
            local t0 = now_s()
            local result = inner(...)
            add_cost(timer_cost, reason_key, now_s() - t0)
            return result
         end
      end
      return set_timer(self, reason, duration, fn, repeating, persistent)
   end
end

local function trackers()
   local result = {}
   local realtime = radiant._sv and radiant._sv.time_tracker
   if realtime then
      result.realtime = realtime
   end
   local calendar = stonehearth.calendar and stonehearth.calendar._sv and stonehearth.calendar._sv._time_tracker
   if calendar then
      result.calendar = calendar
   end
   return result
end

local function patch_trackers()
   for name, tracker in pairs(trackers()) do
      local ok, err = pcall(patch_tracker, tracker)
      if not ok then
         write('could not patch %s timers: %s', name, tostring(err))
      end
   end
end

local function count_timers(tracker)
   local all, active = 0, 0
   for _, bucket in pairs(tracker._sv._buckets) do
      for _, timer in ipairs(bucket) do
         all = all + 1
         if timer.is_active and timer:is_active() then
            active = active + 1
         end
      end
   end
   return all, active
end

-- Live engine objects ----------------------------------------------------------

-- kind -> name of the _radiant.sim function that creates it
local TRACKED = {
   astar = 'create_astar_path_finder',
   direct = 'create_direct_path_finder',
   item_finder = 'create_item_finder',
   spatial_cache = 'create_spatial_cache',
   region3 = 'alloc_region3',
   region2 = 'alloc_region2',
   number_map = 'alloc_number_map',
   string_map = 'alloc_string_map',
}
local KIND_ORDER = { 'astar', 'direct', 'item_finder', 'spatial_cache', 'region3', 'region2', 'number_map', 'string_map' }

local live, made, last_live = {}, {}, {}

local function creation_site()
   -- level 1 is this function, 2 the wrapper, 3 whoever called _radiant.sim
   local info = debug.getinfo(3, 'Sl')
   if not info then
      return '?'
   end
   return (info.short_src or '?'):gsub('^.-mods[/\\]', '') .. ':' .. tostring(info.currentline or '?')
end

local function track_creations()
   local sim = _radiant.sim
   for kind, fn_name in pairs(TRACKED) do
      local create = sim[fn_name]
      if type(create) == 'function' then
         live[kind] = setmetatable({}, { __mode = 'k' })
         made[kind] = 0
         local objects = live[kind]
         local ok, err = pcall(function()
               sim[fn_name] = function(...)
                  local obj = create(...)
                  if obj ~= nil and (type(obj) == 'userdata' or type(obj) == 'table') then
                     objects[obj] = creation_site()
                     made[kind] = made[kind] + 1
                  end
                  return obj
               end
            end)
         if not ok then
            live[kind] = nil
            write('could not track %s: %s', fn_name, tostring(err))
         end
      end
   end
end

local last_entities, last_entity_uris = nil, {}

local function report_entities()
   local total, by_uri = 0, {}
   for _, entity in pairs(_radiant.sim.get_all_entities()) do
      total = total + 1
      local ok, uri = pcall(entity.get_uri, entity)
      uri = ok and uri or '?'
      by_uri[uri] = (by_uri[uri] or 0) + 1
   end
   local growth = {}
   for uri, n in pairs(by_uri) do
      local delta = n - (last_entity_uris[uri] or 0)
      if delta > 0 then
         growth[uri] = { n = n, delta = delta }
      end
   end
   write('  entities %d (%+d): %s', total, total - (last_entities or total),
         top_list(growth, function(e) return e.delta end,
                  function(k, e) return string.format('%s %d (%+d)', k, e.n, e.delta) end))
   last_entities, last_entity_uris = total, by_uri
end

local function report_live()
   local t0 = now_s()
   collectgarbage('collect')
   local took = now_s() - t0

   local parts, growing = {}, {}
   for _, kind in ipairs(KIND_ORDER) do
      local objects = live[kind]
      if objects then
         local n = 0
         for _ in pairs(objects) do
            n = n + 1
         end
         table.insert(parts, string.format('%s %d (+%d made)', kind, n, made[kind]))
         if n > (last_live[kind] or 0) then
            table.insert(growing, kind)
         end
         last_live[kind] = n
         made[kind] = 0
      end
   end
   write('  live after gc (took %dms, lua=%.1fMB): %s', math.floor(took * 1000),
         collectgarbage('count') / 1024, table.concat(parts, ' | '))

   for _, kind in ipairs(growing) do
      local sites = {}
      for _, site in pairs(live[kind]) do
         sites[site] = (sites[site] or 0) + 1
      end
      write('  live %s by site: %s', kind, top_list(sites, function(n) return n end,
            function(k, n) return string.format('%s %d', k, n) end))
   end

   local ok, err = pcall(report_entities)
   if not ok then
      write('  entities failed: %s', tostring(err))
   end
end

-- Citizens ---------------------------------------------------------------------

local last_spins = {}

local function citizen_name(entity)
   local name = radiant.entities.get_custom_name(entity)
   if not name or name == '' then
      name = tostring(entity)
   end
   return name
end

local function each_town(fn)
   for player_id in pairs(stonehearth.population:get_non_npc_populations()) do
      local town = stonehearth.town:get_town(player_id)
      if town then
         fn(town)
      end
   end
end

local function report()
   local speed = stonehearth.game_speed and stonehearth.game_speed:get_game_speed()

   local citizens, spins, frames, searches = 0, 0, 0, 0
   local spin_rows, frame_rows = {}, {}
   local tasks, task_rows = 0, {}

   each_town(function(town)
         for id, entity in town:get_citizens():each() do
            if entity and entity:is_valid() then
               citizens = citizens + 1
               local name = citizen_name(entity)

               local ai = entity:get_component('stonehearth:ai')
               if ai and ai._sv then
                  local count = ai._sv.spin_count or 0
                  local delta = count - (last_spins[id] or count)
                  last_spins[id] = count
                  spins = spins + delta
                  spin_rows[name] = { n = delta, status = ai._sv.status_text_key or '' }

                  local live = 0
                  for _, by_id in pairs(ai._all_execution_frames or {}) do
                     for _ in pairs(by_id) do
                        live = live + 1
                     end
                  end
                  frames = frames + live
                  frame_rows[name] = live
               end

               local finder = entity:get_component('stonehearth:item_finder')
               if finder and finder._item_searches then
                  for _ in pairs(finder._item_searches) do
                     searches = searches + 1
                  end
               end
            end
         end

         for uri, group in pairs(town._task_groups or {}) do
            local n = 0
            for _ in pairs(group._tasks or {}) do
               n = n + 1
            end
            tasks = tasks + n
            task_rows[uri] = (task_rows[uri] or 0) + n
         end
      end)

   write('t=%dm speed=%s lua=%.1fMB citizens=%d spins=%d frames=%d searches=%d tasks=%d',
         math.floor((now_s() - sim_probe._started) / 60), tostring(speed), collectgarbage('count') / 1024,
         citizens, spins, frames, searches, tasks)
   write('  spins: %s', top_list(spin_rows, function(e) return e.n end,
         function(k, e) return string.format('%s %d (%s)', k, e.n, e.status) end))
   write('  frames: %s', top_list(frame_rows, function(n) return n end,
         function(k, n) return string.format('%s %d', k, n) end))

   local timer_parts = {}
   for name, tracker in pairs(trackers()) do
      local all, active = count_timers(tracker)
      table.insert(timer_parts, string.format('%s %d/%d active', name, all, active))
   end
   write('  timers: %s', table.concat(timer_parts, ', '))
   folded_report(timer_cost, 'timer cost')
   folded_report(loop_cost, 'gameloop cost')
   write('  tasks: %s', top_list(task_rows, function(n) return n end,
         function(k, n) return string.format('%s %d', k, n) end))

   timer_cost, loop_cost = {}, {}
end

-- Wrapped now, before the game's services and AI create their objects.
track_creations()

-- Fires after radiant's own 'radiant:init' handler has created the realtime clock.
radiant.events.listen(sim_probe, 'radiant:init', function()
      sim_probe._started = now_s()
      patch_trackers()
      -- The calendar's tracker exists only once the save has loaded.
      radiant.set_realtime_timer('sim_probe patch calendar', 30 * 1000, patch_trackers)
      local reports = 0
      radiant.set_realtime_interval('sim_probe report', REPORT_MINUTES * 60 * 1000, function()
            patch_trackers()
            local ok, err = pcall(report)
            if not ok then
               write('report failed: %s', tostring(err))
            end
            reports = reports + 1
            if reports % LIVE_EVERY == 0 then
               ok, err = pcall(report_live)
               if not ok then
                  write('live report failed: %s', tostring(err))
               end
            end
         end)
      local kinds = {}
      for _, kind in ipairs(KIND_ORDER) do
         if live[kind] then
            table.insert(kinds, kind)
         end
      end
      write('started: report every %dm, live counts every %dm (%s)', REPORT_MINUTES,
            REPORT_MINUTES * LIVE_EVERY, table.concat(kinds, ', '))
   end)

return sim_probe
