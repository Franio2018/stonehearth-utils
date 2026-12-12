-- Path Probe: diagnostics only, changes no game state.
--
-- In a 30-citizen ACE town at 4x the simulation created ~39,000 A* path
-- finders, ~70,000 direct path finders and ~37,000 item finders every 5
-- minutes (sim_probe). This counts who asks for them: every REPORT_MINUTES it
-- logs, per kind, the total and the entity uris that created the most:
--    [path_probe] last 5m direct 70112: stonehearth:animals:sheep 40210, stonehearth:male_1 12000, ...
-- It wraps the _radiant.sim factory functions (it chains with sim_probe's
-- wrappers if that mod is loaded too). The first argument of each factory is
-- the entity the search is for.

local REPORT_MINUTES = 5
local TOP = 10
local KINDS = {
   astar = 'create_astar_path_finder',
   direct = 'create_direct_path_finder',
   item_finder = 'create_item_finder',
}
local ORDER = { 'astar', 'direct', 'item_finder' }

path_probe = {}

local counts = {}   -- kind -> uri -> n
for kind in pairs(KINDS) do
   counts[kind] = {}
end

local function write(format, ...)
   radiant.log.write('path_probe', 0, '[path_probe] ' .. format, ...)
end

local function uri_of(entity)
   if entity == nil then
      return '(none)'
   end
   local ok, uri = pcall(function() return entity:get_uri() end)
   return ok and uri or '?'
end

local function wrap()
   local sim = _radiant and _radiant.sim
   if not sim then
      return 'no _radiant.sim'
   end
   local wrapped = {}
   for kind, fn_name in pairs(KINDS) do
      local original = sim[fn_name]
      if type(original) == 'function' then
         local map = counts[kind]
         local ok = pcall(function()
               sim[fn_name] = function(entity, ...)
                  local uri = uri_of(entity)
                  map[uri] = (map[uri] or 0) + 1
                  return original(entity, ...)
               end
            end)
         if ok then
            wrapped[#wrapped + 1] = kind
         end
      end
   end
   return 'wrapped ' .. table.concat(wrapped, ', ')
end

local function report()
   for _, kind in ipairs(ORDER) do
      local list, total = {}, 0
      for uri, n in pairs(counts[kind]) do
         list[#list + 1] = { uri = uri, n = n }
         total = total + n
      end
      table.sort(list, function(a, b) return a.n > b.n end)
      local parts = {}
      for i = 1, math.min(TOP, #list) do
         parts[#parts + 1] = string.format('%s %d', list[i].uri, list[i].n)
      end
      write('last %dm %s %d: %s', REPORT_MINUTES, kind, total, table.concat(parts, ', '))
      -- Clear in place: the factory wrappers hold this same table.
      local map = counts[kind]
      for uri in pairs(map) do
         map[uri] = nil
      end
   end
end

local status = wrap()

-- A* outcomes. A* runs as simulation jobs and was ~25% of the server thread
-- in a 30-citizen town at 2x. Searches that end "exhausted" (no path) cover
-- the most ground and are often retried, so they are the waste to look for.
-- Every engine A* search goes through stonehearth's AStarSearch (Lua), which
-- gets _on_solved / _on_exhausted callbacks; this counts the first outcome of
-- each search, the real time it took, and who asked.
local astar = {}
local function astar_reset()
   astar = { started = 0, solved = 0, exhausted = 0, stopped = 0, solve_ms = 0, exhaust_ms = 0,
             exhausted_by = {}, stopped_by = {},
             -- outcome x topology.are_connected(requester, first destination) at the start
             conn = { solved = { yes = 0, no = 0, err = 0 }, exhausted = { yes = 0, no = 0, err = 0 } },
             repeats = 0, exhausted_dest = {},
             -- where the search started: at the requester ('here') or ahead of it (think-ahead from
             -- a predicted location), and whether that start is standable
             start = { solved = { here = 0, ahead = 0, standable = 0, unstandable = 0, err = 0 },
                       exhausted = { here = 0, ahead = 0, standable = 0, unstandable = 0, err = 0 } },
             recovered = 0, recovered_moved = 0,
             fail_by_id = {}, last_requester = {},   -- destination entity id -> count / { who, start }
             fail_who = {}, solved_by_id = {},       -- destination id -> requester -> count / successes by anyone
             -- straight-line distance from the search start to the destination, by outcome
             dist = { solved = { 0, 0, 0, 0, 0, 0 }, exhausted = { 0, 0, 0, 0, 0, 0 } },
             path_len_max = 0, path_len_sum = 0, path_len_n = 0,
             -- per requester: { solved, exhausted, cells = { 16-block cell of exhausted starts }, n_cells, last = start }
             req = {} }
end
astar_reset()

local function now_ms()
   return _host:get_realtime() * 1000
end

-- a citizen's name with its body model, else the uri
local function who(entity)
   local uri = uri_of(entity)
   local ok, name = pcall(function() return radiant.entities.get_custom_name(entity) end)
   if ok and name and name ~= '' then
      return string.format('%s (%s)', name, uri:match('([^:]+)$') or uri)
   end
   return uri
end

-- when each (requester, destination) pair last ended exhausted, to count
-- searches that repeat a failure seen in the last REPEAT_MS
local REPEAT_MS = 60 * 1000
local last_fail = {}

local function id_of(entity)
   local ok, id = pcall(function() return entity:get_id() end)
   return ok and id or '?'
end

local function far(a, b)
   if a == nil or b == nil then
      return true
   end
   local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
   return dx * dx + dy * dy + dz * dz > 4
end

local function start_info(entity, start)
   local ok, where = pcall(function() return far(radiant.entities.get_world_grid_location(entity), start) and 'ahead' or 'here' end)
   local ok2, standable = pcall(function() return radiant.terrain.is_standable(entity, start) end)
   local stand = not ok2 and 'err' or (standable and 'standable' or 'unstandable')
   return ok and where or 'ahead', stand
end

-- distance buckets: <50, 50-150, 150-300, 300-450, 450+, unknown
local DIST_EDGES = { 50, 150, 300, 450 }
local function dist_bucket(start, dest)
   local ok, d = pcall(function()
         local loc = radiant.entities.get_world_grid_location(dest)
         local dx, dy, dz = loc.x - start.x, loc.y - start.y, loc.z - start.z
         return math.sqrt(dx * dx + dy * dy + dz * dz)
      end)
   if not ok or not d then
      return 6
   end
   for i, edge in ipairs(DIST_EDGES) do
      if d < edge then
         return i
      end
   end
   return 5
end

local function req_of(who)
   local r = astar.req[who]
   if not r then
      r = { solved = 0, exhausted = 0, cells = {}, n_cells = 0 }
      astar.req[who] = r
   end
   return r
end

local function count_start(bucket, s)
   if s.where then
      bucket[s.where] = bucket[s.where] + 1
      bucket[s.stand] = bucket[s.stand] + 1
   end
end

-- where a destination entity is and whether anyone can stand next to it
local function describe(id, n, last, by_who, solved)
   local e = radiant.entities.get_entity(id)
   if not e then
      return string.format('#%d x%d: destroyed', id, n)
   end
   local loc = radiant.entities.get_world_grid_location(e)
   local place
   local ok, parent = pcall(function() return e:get_component('mob'):get_parent() end)
   if not loc then
      place = 'not in the world'
   elseif ok and parent and parent:get_id() ~= 1 then
      place = 'on/in ' .. uri_of(parent)
   else
      place = 'on the ground'
   end
   local ok_c, container = pcall(function()
         local inv = stonehearth.inventory:get_inventory(radiant.entities.get_player_id(e))
         return inv and inv:container_for(e)
      end)
   if ok_c and container then
      place = place .. ', stored in ' .. uri_of(container)
   end
   local spot, around, total = '?', 0, 0
   if loc then
      local Point3 = _radiant.csg.Point3
      local ok_s, own = pcall(function() return radiant.terrain.is_standable(loc) end)
      spot = ok_s and (own and 'yes' or 'no') or '?'
      for dy = -1, 1 do
         for dx = -1, 1 do
            for dz = -1, 1 do
               if dx ~= 0 or dz ~= 0 then
                  total = total + 1
                  local ok_n, st = pcall(function() return radiant.terrain.is_standable(Point3(loc.x + dx, loc.y + dy, loc.z + dz)) end)
                  if ok_n and st then
                     around = around + 1
                  end
               end
            end
         end
      end
   end
   local dist = '?'
   if last and loc and last.start then
      local s = last.start
      dist = string.format('%.0f', math.sqrt((s.x - loc.x) ^ 2 + (s.y - loc.y) ^ 2 + (s.z - loc.z) ^ 2))
   end
   local who_list = {}
   for w, k in pairs(by_who or {}) do
      who_list[#who_list + 1] = { w = w, k = k }
   end
   table.sort(who_list, function(a, b) return a.k > b.k end)
   local who_parts = {}
   for i = 1, math.min(3, #who_list) do
      who_parts[#who_parts + 1] = string.format('%s %d', who_list[i].w, who_list[i].k)
   end
   return string.format('#%d %s x%d: at %s, %s; own spot standable %s, standable neighbours %d/%d; last asked by %s from %s blocks; failed for %d requesters: %s; solved by anyone %d',
         id, uri_of(e), n, loc and string.format('(%d,%d,%d)', loc.x, loc.y, loc.z) or '-', place, spot, around, total,
         last and last.who or '?', dist, #who_list, table.concat(who_parts, ', '), solved or 0)
end

local function connected(a, b)
   local ok, r = pcall(function() return _radiant.sim.topology.are_connected(a, b) end)
   if not ok then
      return 'err'
   end
   return r and 'yes' or 'no'
end

local function patch_astar()
   local AStar = radiant.mods.require('stonehearth.components.pathfinder.astar_search')
   if type(AStar) ~= 'table' or type(AStar._start_pathfinder) ~= 'function' or type(AStar._on_solved) ~= 'function'
         or type(AStar._on_exhausted) ~= 'function' or type(AStar._stop_pathfinder) ~= 'function' then
      return 'astar outcomes: AStarSearch not found'
   end
   local original_start, original_solved = AStar._start_pathfinder, AStar._on_solved
   local original_exhausted, original_stop = AStar._on_exhausted, AStar._stop_pathfinder

   function AStar:_start_pathfinder(dest, ...)
      if not self._pathfinder then   -- a new engine search, not another destination
         self._pp_t0 = now_ms()
         self._pp_done = false
         self._pp_uri = who(self._entity)
         self._pp_conn = connected(self._entity, dest)
         self._pp_key = tostring(id_of(self._entity)) .. ':' .. tostring(id_of(dest))
         self._pp_dest_uri = uri_of(dest)
         self._pp_where, self._pp_stand = start_info(self._entity, self._start_location)
         self._pp_dist = dist_bucket(self._start_location, dest)
         astar.started = astar.started + 1
      end
      return original_start(self, dest, ...)
   end

   function AStar:_on_solved(...)
      local solved_path = ...
      if self._pp_t0 and not self._pp_done then
         self._pp_done = true
         astar.solved = astar.solved + 1
         astar.solve_ms = astar.solve_ms + (now_ms() - self._pp_t0)
         local c = astar.conn.solved
         c[self._pp_conn or 'err'] = c[self._pp_conn or 'err'] + 1
         count_start(astar.start.solved, { where = self._pp_where, stand = self._pp_stand })
         local rq = req_of(self._pp_uri or '?')
         rq.solved = rq.solved + 1
         local b = astar.dist.solved
         b[self._pp_dist or 6] = b[self._pp_dist or 6] + 1
         local okl, len = pcall(function() return solved_path:get_path_length() end)
         if okl and type(len) == 'number' then
            astar.path_len_max = math.max(astar.path_len_max, len)
            astar.path_len_sum = astar.path_len_sum + len
            astar.path_len_n = astar.path_len_n + 1
         end
         local okd, did = pcall(function() return solved_path:get_destination():get_id() end)
         if okd and did then
            astar.solved_by_id[did] = (astar.solved_by_id[did] or 0) + 1
         end
         local f = self._pp_key and last_fail[self._pp_key]
         if f and now_ms() - f.t < REPEAT_MS then
            astar.recovered = astar.recovered + 1
            if far(f.start, self._start_location) then
               astar.recovered_moved = astar.recovered_moved + 1
            end
         end
      end
      return original_solved(self, ...)
   end

   function AStar:_on_exhausted(...)
      if self._pp_t0 and not self._pp_done then
         self._pp_done = true
         astar.exhausted = astar.exhausted + 1
         astar.exhaust_ms = astar.exhaust_ms + (now_ms() - self._pp_t0)
         local c = astar.conn.exhausted
         c[self._pp_conn or 'err'] = c[self._pp_conn or 'err'] + 1
         count_start(astar.start.exhausted, { where = self._pp_where, stand = self._pp_stand })
         local rq = req_of(self._pp_uri or '?')
         rq.exhausted = rq.exhausted + 1
         local st = self._start_location
         if st and st.x then
            local cell = string.format('%d,%d,%d', math.floor(st.x / 16), math.floor(st.y / 16), math.floor(st.z / 16))
            if not rq.cells[cell] then
               rq.cells[cell] = true
               rq.n_cells = rq.n_cells + 1
            end
            rq.last = string.format('(%d,%d,%d)', st.x, st.y, st.z)
         end
         local eb = astar.dist.exhausted
         eb[self._pp_dist or 6] = eb[self._pp_dist or 6] + 1
         local now = now_ms()
         local key = self._pp_key
         if key then
            local last = last_fail[key]
            if last and now - last.t < REPEAT_MS then
               astar.repeats = astar.repeats + 1
            end
            last_fail[key] = { t = now, start = self._start_location }
         end
         local d = self._pp_dest_uri or '?'
         astar.exhausted_dest[d] = (astar.exhausted_dest[d] or 0) + 1
         for dest_id in pairs(self._destinations or {}) do
            astar.fail_by_id[dest_id] = (astar.fail_by_id[dest_id] or 0) + 1
            local fw = astar.fail_who[dest_id]
            if not fw then
               fw = {}
               astar.fail_who[dest_id] = fw
            end
            local w = self._pp_uri or '?'
            fw[w] = (fw[w] or 0) + 1
            astar.last_requester[dest_id] = { who = self._pp_uri, start = self._start_location }
         end
         local uri = self._pp_uri or '?'
         astar.exhausted_by[uri] = (astar.exhausted_by[uri] or 0) + 1
      end
      return original_exhausted(self, ...)
   end

   function AStar:_stop_pathfinder(...)
      if self._pathfinder and self._pp_t0 and not self._pp_done then
         self._pp_done = true
         astar.stopped = astar.stopped + 1
         local uri = self._pp_uri or '?'
         astar.stopped_by[uri] = (astar.stopped_by[uri] or 0) + 1
      end
      return original_stop(self, ...)
   end
   return 'astar outcomes: patched'
end

local function top_of(map)
   local list = {}
   for k, n in pairs(map) do
      list[#list + 1] = { k = k, n = n }
   end
   table.sort(list, function(a, b) return a.n > b.n end)
   local parts = {}
   for i = 1, math.min(6, #list) do
      parts[#parts + 1] = string.format('%s %d', list[i].k, list[i].n)
   end
   return table.concat(parts, ', ')
end

local function astar_report()
   local a = astar
   write('last %dm astar searches %d: solved %d (avg %.0f ms), exhausted %d (avg %.0f ms), stopped before a result %d',
         REPORT_MINUTES, a.started, a.solved, a.solved > 0 and a.solve_ms / a.solved or 0,
         a.exhausted, a.exhausted > 0 and a.exhaust_ms / a.exhausted or 0, a.stopped)
   write('  topology at start: exhausted %d not connected / %d connected / %d unknown; solved %d not connected / %d connected / %d unknown',
         a.conn.exhausted.no, a.conn.exhausted.yes, a.conn.exhausted.err,
         a.conn.solved.no, a.conn.solved.yes, a.conn.solved.err)
   write('  exhausted again within %ds of the same requester failing on the same destination: %d of %d',
         REPEAT_MS / 1000, a.repeats, a.exhausted)
   local se, ss = a.start.exhausted, a.start.solved
   write('  search start: exhausted %d at the requester / %d ahead of it, %d standable / %d not / %d unknown; solved %d / %d, %d / %d / %d',
         se.here, se.ahead, se.standable, se.unstandable, se.err, ss.here, ss.ahead, ss.standable, ss.unstandable, ss.err)
   write('  solved within %ds after the same requester failed on the same destination: %d (%d from a start more than 2 blocks away)',
         REPEAT_MS / 1000, a.recovered, a.recovered_moved)
   local ds, dx = a.dist.solved, a.dist.exhausted
   write('  distance start->destination (<50 / 50-150 / 150-300 / 300-450 / 450+ / unknown): solved %d / %d / %d / %d / %d / %d; exhausted %d / %d / %d / %d / %d / %d; solved path length avg %.0f, max %.0f',
         ds[1], ds[2], ds[3], ds[4], ds[5], ds[6], dx[1], dx[2], dx[3], dx[4], dx[5], dx[6],
         a.path_len_n > 0 and a.path_len_sum / a.path_len_n or 0, a.path_len_max)
   write('  most exhausted destinations: %s', top_of(a.exhausted_dest))
   write('  most exhausted: %s', top_of(a.exhausted_by))
   local rl = {}
   for who, r in pairs(a.req) do
      if r.exhausted > 0 then
         rl[#rl + 1] = { who = who, r = r }
      end
   end
   table.sort(rl, function(x, y) return x.r.exhausted > y.r.exhausted end)
   for i = 1, math.min(8, #rl) do
      local r = rl[i].r
      write('  requester %s: exhausted %d, solved %d (%.0f%% failed); failed from %d different 16-block areas, last from %s',
            rl[i].who, r.exhausted, r.solved, 100 * r.exhausted / (r.exhausted + r.solved), r.n_cells, r.last or '?')
   end
   local ids = {}
   for id, n in pairs(a.fail_by_id) do
      ids[#ids + 1] = { id = id, n = n }
   end
   table.sort(ids, function(x, y) return x.n > y.n end)
   for i = 1, math.min(6, #ids) do
      local ok, line = pcall(describe, ids[i].id, ids[i].n, a.last_requester[ids[i].id], a.fail_who[ids[i].id], a.solved_by_id[ids[i].id])
      write('  failing destination %s', ok and line or ('#' .. tostring(ids[i].id) .. ': ' .. tostring(line)))
   end
   local now = now_ms()
   for key, f in pairs(last_fail) do
      if now - f.t >= REPEAT_MS then
         last_fail[key] = nil
      end
   end
   write('  most stopped: %s', top_of(a.stopped_by))
   astar_reset()
end

radiant.events.listen(path_probe, 'radiant:init', function()
      local ok, astar_status = pcall(patch_astar)
      write('started (%s; %s), report every %dm', status, ok and tostring(astar_status) or tostring(astar_status), REPORT_MINUTES)
      radiant.set_realtime_interval('path_probe report', REPORT_MINUTES * 60 * 1000, function()
            local ok, err = pcall(report)
            if not ok then
               write('report failed: %s', tostring(err))
            end
            ok, err = pcall(astar_report)
            if not ok then
               write('astar report failed: %s', tostring(err))
            end
         end)
   end)

return path_probe
