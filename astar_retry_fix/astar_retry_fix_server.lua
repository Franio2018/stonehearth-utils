-- A* Retry Fix: don't re-run an A* search that just failed.
--
-- WITHDRAWN, do not install. Task 25 (same save and settings as task 24): it
-- skipped ~23.6k searches in 20 min, but exhausted searches didn't drop
-- (28.7k vs 26.5k), solved ones fell (12.1k vs 16.7k), idle rose (6.5-11% vs
-- 3-8%) and the sampler got worse. ~1000 failed requester/destination pairs
-- per 5 min were solved later, so many failures are transient and holding
-- them for 20 s delays real work. Kept for reference only.
--
-- In a 30-citizen ACE town at 2x (path_probe, task 24), 60-75% of all A*
-- searches ended "exhausted" (no path), 220-310 ms each, and 93-97% of those
-- repeated a failure of the same requester on the same destination within
-- 60 s: the AI rejects, thinks again, picks the same item or storage and
-- searches again. Searches are deterministic: same start, same destination,
-- same world, same result.
--
-- This remembers, per requester and destination, the last exhausted search
-- (where it started, where the destination was, how long it took). For
-- RETRY_MS after that, a new search from (almost) the same start to the same,
-- unmoved destination is not sent to the engine. The caller gets its
-- exhausted callback after the time the real search took, so the AI's retry
-- pace doesn't change; the retry just costs nothing. A solved search clears
-- the entry. If the world changes so the destination becomes reachable, the
-- citizen notices at most RETRY_MS later.
--
-- Covers every search made through the pathfinder component's
-- find_path_to_entity (stonehearth:find_path_to_entity and
-- stonehearth:find_path_to_reachable_entity, used by vanilla and ACE actions).

local RETRY_MS = 20 * 1000
local START_SLACK = 2           -- blocks the requester may have moved from the failed search's start
local MIN_DELAY_MS, MAX_DELAY_MS = 50, 2000
local REPORT_MINUTES = 5

astar_retry_fix = {}

local failures = {}   -- requester id -> destination id -> { t, start, dest_loc, ms }
local stats

local function stats_reset()
   stats = { skipped = 0, recorded = 0, start_moved = 0, dest_moved = 0, cleared = 0 }
end
stats_reset()

local function write(format, ...)
   radiant.log.write('astar_retry_fix', 0, '[astar_retry_fix] ' .. format, ...)
end

local function now_ms()
   return _host:get_realtime() * 1000
end

local function location_of(entity)
   local ok, loc = pcall(function() return radiant.entities.get_world_grid_location(entity) end)
   return ok and loc or nil
end

local function same_point(a, b)
   if a == nil or b == nil then
      return a == b
   end
   return a.x == b.x and a.y == b.y and a.z == b.z
end

local function near(a, b)
   if a == nil or b == nil then
      return false
   end
   local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
   return dx * dx + dy * dy + dz * dz <= START_SLACK * START_SLACK
end

-- the exhausted search of this requester and destination that a new one would repeat, or nil
local function recent_failure(requester_id, dest, start)
   local by_dest = failures[requester_id]
   local dest_id = dest:get_id()
   local f = by_dest and by_dest[dest_id]
   if not f then
      return nil
   end
   if now_ms() - f.t >= RETRY_MS then
      by_dest[dest_id] = nil
      return nil
   end
   if not same_point(location_of(dest), f.dest_loc) then
      stats.dest_moved = stats.dest_moved + 1
      return nil
   end
   if not near(start, f.start) then
      stats.start_moved = stats.start_moved + 1
      return nil
   end
   return f
end

-- stands in for the AStarDestructor that find_path_to_entity returns
local function skipped_search(entity, delay_ms, exhausted_cb)
   local handle = {}
   local timer
   if exhausted_cb then
      timer = radiant.set_realtime_timer('astar_retry_fix exhausted', delay_ms, function()
            timer = nil
            exhausted_cb()
         end)
   end
   function handle:destroy()
      if timer then
         timer:destroy()
         timer = nil
      end
   end
   function handle:get_progress()
      return 'astar search skipped: the same search failed less than ' .. (RETRY_MS / 1000) .. ' s ago'
   end
   function handle:get_pathfinder_metadata()
      return { entity_id = entity:get_id(), job_id = -1 }
   end
   return handle
end

local function patch()
   local AStar = radiant.mods.require('stonehearth.components.pathfinder.astar_search')
   local PathFinder = radiant.mods.require('stonehearth.components.pathfinder.pathfinder_component')
   if type(AStar) ~= 'table' or type(AStar._start_pathfinder) ~= 'function' or type(AStar._on_solved) ~= 'function'
         or type(AStar._on_exhausted) ~= 'function' then
      return 'AStarSearch not found, not active'
   end
   if type(PathFinder) ~= 'table' or type(PathFinder.find_path_to_entity) ~= 'function' then
      return 'PathFinderComponent not found, not active'
   end

   local original_start, original_solved, original_exhausted = AStar._start_pathfinder, AStar._on_solved, AStar._on_exhausted
   local original_find = PathFinder.find_path_to_entity

   function AStar:_start_pathfinder(dest, ...)
      if not self._pathfinder then   -- a new engine search, not another destination
         self._arf_t0 = now_ms()
      end
      return original_start(self, dest, ...)
   end

   function AStar:_on_exhausted(...)
      local ok, err = pcall(function()
            local requester_id = self._entity:get_id()
            local by_dest = failures[requester_id]
            if not by_dest then
               by_dest = {}
               failures[requester_id] = by_dest
            end
            local t = now_ms()
            local ms = self._arf_t0 and (t - self._arf_t0) or MIN_DELAY_MS
            for dest_id in pairs(self._destinations) do
               local dest = radiant.entities.get_entity(dest_id)
               if dest then
                  by_dest[dest_id] = { t = t, start = self._start_location, dest_loc = location_of(dest), ms = ms }
                  stats.recorded = stats.recorded + 1
               end
            end
         end)
      if not ok then
         write('recording a failure failed: %s', tostring(err))
      end
      return original_exhausted(self, ...)
   end

   function AStar:_on_solved(path, ...)
      pcall(function()
            local by_dest = failures[self._entity:get_id()]
            local id = path:get_destination():get_id()
            if by_dest and by_dest[id] then
               by_dest[id] = nil
               stats.cleared = stats.cleared + 1
            end
         end)
      return original_solved(self, path, ...)
   end

   function PathFinder:find_path_to_entity(location, item, solved_cb, exhausted_cb, managed)
      local ok, f = pcall(recent_failure, self._entity:get_id(), item, location)
      if ok and f then
         stats.skipped = stats.skipped + 1
         local delay = math.max(MIN_DELAY_MS, math.min(MAX_DELAY_MS, f.ms))
         return skipped_search(self._entity, delay, exhausted_cb)
      end
      return original_find(self, location, item, solved_cb, exhausted_cb, managed)
   end
   return 'active'
end

local function report()
   local s = stats
   write('last %dm: skipped %d repeated A* searches; recorded %d failures, %d cleared by a later path; not skipped because the requester moved %d, the destination moved %d',
         REPORT_MINUTES, s.skipped, s.recorded, s.cleared, s.start_moved, s.dest_moved)
   stats_reset()
   local now = now_ms()
   for requester_id, by_dest in pairs(failures) do
      for dest_id, f in pairs(by_dest) do
         if now - f.t >= RETRY_MS then
            by_dest[dest_id] = nil
         end
      end
      if next(by_dest) == nil then
         failures[requester_id] = nil
      end
   end
end

radiant.events.listen(astar_retry_fix, 'radiant:init', function()
      local ok, status = pcall(patch)
      write('started (%s), retry window %d s, report every %dm', ok and status or ('patch failed: ' .. tostring(status)),
            RETRY_MS / 1000, REPORT_MINUTES)
      radiant.set_realtime_interval('astar_retry_fix report', REPORT_MINUTES * 60 * 1000, function()
            local ok, err = pcall(report)
            if not ok then
               write('report failed: %s', tostring(err))
            end
         end)
   end)

return astar_retry_fix
