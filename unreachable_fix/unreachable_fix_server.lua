-- Unreachable Fix: stop offering items nobody can get to.
--
-- In a 30-citizen ACE town at 2x (path_probe, tasks 24-27), 60-80% of all A*
-- searches end "exhausted" (no path, ~300 ms each), and a handful of entities
-- take most of them: a bone candle holder failed 3501 times in 5 minutes,
-- undead loot 1914, an iron input bin 783. Some lie on ground nobody can walk
-- to, some are containers walled in by buildings, some are stored in such a
-- container. The item finders (vanilla's and ACE's restock search, both use
-- ItemSearch) keep offering them as "reachable"; the citizen's A* fails, the
-- AI rejects and gets the same item again.
--
-- This watches A* outcomes per destination. When a destination failed at
-- least MIN_FAILS times within WINDOW_MS, from at least two different
-- requesters or starting areas, and nobody reached it in that time, it is
-- hidden from item finders for MARK_MS (doubling on each new marking, up to
-- MAX_MARK_MS). Any solved path to it clears it at once. Hidden items are
-- simply not offered, so the citizen takes another item or other work. A*
-- searches asked for directly are never blocked (that was tried in
-- astar_retry_fix and didn't help).
--
-- v2 (task 29b): failures follow the destination, not where the requester
-- stands (top failing requesters fail from 22-159 different areas), while a
-- few requesters, e.g. ones inside the same room, do reach it, and each of
-- their paths cleared the shared marking. So also hide a destination from
-- one requester's item searches after PAIR_FAILS failures of that requester
-- on it within WINDOW_MS (same backoff); only that requester reaching it
-- clears that.

local WINDOW_MS = 60 * 1000
local MIN_FAILS = 3
local PAIR_FAILS = 2
local AREA = 16                      -- blocks; starts in different AREA cells count as different spots
local MARK_MS, MAX_MARK_MS = 60 * 1000, 10 * 60 * 1000
local REPORT_MINUTES = 5

unreachable_fix = {}

local dests = {}   -- destination id -> { first, fails, sources = {}, n_sources, until_t, mark_ms, uri }
local pairs_by_req = {}   -- requester id -> destination id -> { first, fails, until_t, mark_ms }
local stats

local function stats_reset()
   stats = { marked = 0, remarked = 0, hidden = 0, cleared = 0, marked_uri = {},
             pair_marked = 0, pair_hidden = 0, pair_cleared = 0 }
end
stats_reset()

local function write(format, ...)
   radiant.log.write('unreachable_fix', 0, '[unreachable_fix] ' .. format, ...)
end

local function now_ms()
   return _host:get_realtime() * 1000
end

local function id_of(entity)
   local ok, id = pcall(function() return entity:get_id() end)
   return ok and id or nil
end

-- 'all' when hidden from everyone, 'pair' when only from this requester, else nil
local function hidden(item, requester)
   local id = id_of(item)
   if not id then
      return nil
   end
   local t = now_ms()
   local d = dests[id]
   if d and d.until_t and t < d.until_t then
      return 'all'
   end
   local rid = requester and id_of(requester)
   local by_dest = rid and pairs_by_req[rid]
   local pr = by_dest and by_dest[id]
   if pr and pr.until_t and t < pr.until_t then
      return 'pair'
   end
   return nil
end

local function note_pair_failure(dest_id, entity)
   local rid = id_of(entity)
   if not rid then
      return
   end
   local t = now_ms()
   local by_dest = pairs_by_req[rid]
   if not by_dest then
      by_dest = {}
      pairs_by_req[rid] = by_dest
   end
   local pr = by_dest[dest_id]
   if not pr then
      pr = {}
      by_dest[dest_id] = pr
   end
   if not pr.first or t - pr.first > WINDOW_MS then
      pr.first, pr.fails = t, 0
   end
   pr.fails = pr.fails + 1
   if pr.fails >= PAIR_FAILS and not (pr.until_t and t < pr.until_t) then
      pr.mark_ms = pr.mark_ms and math.min(MAX_MARK_MS, pr.mark_ms * 2) or MARK_MS
      pr.until_t = t + pr.mark_ms
      pr.first = nil
      stats.pair_marked = stats.pair_marked + 1
   end
end

local function count_hidden(kind)
   if kind == 'all' then
      stats.hidden = stats.hidden + 1
   else
      stats.pair_hidden = stats.pair_hidden + 1
   end
end

local function source_key(entity, start)
   local ok, id = pcall(function() return entity:get_id() end)
   local cell = '?'
   if start and start.x then
      cell = string.format('%d,%d,%d', math.floor(start.x / AREA), math.floor(start.y / AREA), math.floor(start.z / AREA))
   end
   return tostring(ok and id or '?') .. '@' .. cell
end

local function note_failure(dest_id, entity, start)
   local t = now_ms()
   local d = dests[dest_id]
   if not d then
      d = {}
      dests[dest_id] = d
   end
   if not d.first or t - d.first > WINDOW_MS then
      d.first, d.fails, d.sources, d.n_sources = t, 0, {}, 0
   end
   d.fails = d.fails + 1
   local key = source_key(entity, start)
   if not d.sources[key] then
      d.sources[key] = true
      d.n_sources = d.n_sources + 1
   end
   if d.fails >= MIN_FAILS and d.n_sources >= 2 and not (d.until_t and t < d.until_t) then
      if d.mark_ms then
         d.mark_ms = math.min(MAX_MARK_MS, d.mark_ms * 2)
         stats.remarked = stats.remarked + 1
      else
         d.mark_ms = MARK_MS
         stats.marked = stats.marked + 1
      end
      d.until_t = t + d.mark_ms
      d.first = nil   -- the next marking needs fresh evidence
      local e = radiant.entities.get_entity(dest_id)
      local ok, uri = pcall(function() return e:get_uri() end)
      d.uri = ok and uri or '?'
      stats.marked_uri[d.uri] = (stats.marked_uri[d.uri] or 0) + 1
   end
end

local function patch()
   local AStar = radiant.mods.require('stonehearth.components.pathfinder.astar_search')
   local ItemSearch = radiant.mods.require('stonehearth.components.item_finder.item_search')
   if type(AStar) ~= 'table' or type(AStar._on_solved) ~= 'function' or type(AStar._on_exhausted) ~= 'function' then
      return 'AStarSearch not found, not active'
   end
   if type(ItemSearch) ~= 'table' or type(ItemSearch._call_found_cb) ~= 'function'
         or type(ItemSearch.add_reappraise_cb) ~= 'function' or type(ItemSearch.remove_reappraise_cb) ~= 'function' then
      return 'ItemSearch not found, not active'
   end
   local original_solved, original_exhausted = AStar._on_solved, AStar._on_exhausted
   local original_call_found_cb = ItemSearch._call_found_cb
   local original_add_reappraise, original_remove_reappraise = ItemSearch.add_reappraise_cb, ItemSearch.remove_reappraise_cb

   function AStar:_on_exhausted(...)
      local ok, err = pcall(function()
            for dest_id in pairs(self._destinations) do
               note_failure(dest_id, self._entity, self._start_location)
               note_pair_failure(dest_id, self._entity)
            end
         end)
      if not ok then
         write('noting a failure failed: %s', tostring(err))
      end
      return original_exhausted(self, ...)
   end

   function AStar:_on_solved(path, ...)
      pcall(function()
            local id = path:get_destination():get_id()
            local by_dest = pairs_by_req[self._entity:get_id()]
            local pr = by_dest and by_dest[id]
            if pr then
               if pr.until_t and now_ms() < pr.until_t then
                  stats.pair_cleared = stats.pair_cleared + 1
               end
               by_dest[id] = nil
            end
            local d = dests[id]
            if d then
               if d.until_t and now_ms() < d.until_t then
                  stats.cleared = stats.cleared + 1
               end
               dests[id] = nil
            end
         end)
      return original_solved(self, path, ...)
   end

   function ItemSearch:_call_found_cb(found_cb, item, ...)
      local kind = item and hidden(item, self._entity)
      if kind then
         count_hidden(kind)
         return false
      end
      return original_call_found_cb(self, found_cb, item, ...)
   end

   -- reappraised items go straight to the callbacks, so wrap them
   function ItemSearch:add_reappraise_cb(cb)
      self._urf_wrapped = self._urf_wrapped or {}
      local wrapped = self._urf_wrapped[cb]
      local requester = self._entity
      if not wrapped then
         wrapped = function(item, ...)
            local kind = item and hidden(item, requester)
            if kind then
               count_hidden(kind)
               return
            end
            return cb(item, ...)
         end
         self._urf_wrapped[cb] = wrapped
      end
      return original_add_reappraise(self, wrapped)
   end

   function ItemSearch:remove_reappraise_cb(cb)
      local wrapped = self._urf_wrapped and self._urf_wrapped[cb]
      if wrapped then
         self._urf_wrapped[cb] = nil
         return original_remove_reappraise(self, wrapped)
      end
      return original_remove_reappraise(self, cb)
   end
   return 'active'
end

local function report()
   local t = now_ms()
   local now_hidden, longest = 0, 0
   for id, d in pairs(dests) do
      if d.until_t and t < d.until_t then
         now_hidden = now_hidden + 1
         longest = math.max(longest, d.mark_ms or 0)
      else
         -- forget it once there's no fresh evidence and no recent marking to back off from
         local fresh = d.first and t - d.first <= WINDOW_MS
         local recent_mark = d.until_t and t - d.until_t <= MAX_MARK_MS
         if not fresh and not recent_mark then
            dests[id] = nil
         end
      end
   end
   local list = {}
   for uri, n in pairs(stats.marked_uri) do
      list[#list + 1] = { uri = uri, n = n }
   end
   table.sort(list, function(a, b) return a.n > b.n end)
   local parts = {}
   for i = 1, math.min(6, #list) do
      parts[#parts + 1] = string.format('%s %d', list[i].uri, list[i].n)
   end
   local pairs_now = 0
   for rid, by_dest in pairs(pairs_by_req) do
      for did, pr in pairs(by_dest) do
         if pr.until_t and t < pr.until_t then
            pairs_now = pairs_now + 1
         elseif not (pr.first and t - pr.first <= WINDOW_MS) and not (pr.until_t and t - pr.until_t <= MAX_MARK_MS) then
            by_dest[did] = nil
         end
      end
      if next(by_dest) == nil then
         pairs_by_req[rid] = nil
      end
   end
   write('last %dm: marked %d destinations unreachable (%d again, longer), hid them from item finders %d times, %d cleared by a path; hidden now %d (longest %d s); marked: %s',
         REPORT_MINUTES, stats.marked, stats.remarked, stats.hidden, stats.cleared, now_hidden, longest / 1000, table.concat(parts, ', '))
   write('  per requester: marked %d requester/destination pairs, hid %d times, %d cleared by that requester reaching it; pairs hidden now %d',
         stats.pair_marked, stats.pair_hidden, stats.pair_cleared, pairs_now)
   stats_reset()
end

radiant.events.listen(unreachable_fix, 'radiant:init', function()
      local ok, status = pcall(patch)
      write('started (%s): hide a destination after %d failed A* searches from 2+ requesters/areas within %d s, and from one requester after %d of its own, for %d s doubling up to %d s; report every %dm',
            ok and status or ('patch failed: ' .. tostring(status)), MIN_FAILS, WINDOW_MS / 1000, PAIR_FAILS, MARK_MS / 1000, MAX_MARK_MS / 1000, REPORT_MINUTES)
      radiant.set_realtime_interval('unreachable_fix report', REPORT_MINUTES * 60 * 1000, function()
            local ok, err = pcall(report)
            if not ok then
               write('report failed: %s', tostring(err))
            end
         end)
   end)

return unreachable_fix
