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
             repeats = 0, exhausted_dest = {} }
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
         astar.started = astar.started + 1
      end
      return original_start(self, dest, ...)
   end

   function AStar:_on_solved(...)
      if self._pp_t0 and not self._pp_done then
         self._pp_done = true
         astar.solved = astar.solved + 1
         astar.solve_ms = astar.solve_ms + (now_ms() - self._pp_t0)
         local c = astar.conn.solved
         c[self._pp_conn or 'err'] = c[self._pp_conn or 'err'] + 1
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
         local now = now_ms()
         local key = self._pp_key
         if key then
            local last = last_fail[key]
            if last and now - last < REPEAT_MS then
               astar.repeats = astar.repeats + 1
            end
            last_fail[key] = now
         end
         local d = self._pp_dest_uri or '?'
         astar.exhausted_dest[d] = (astar.exhausted_dest[d] or 0) + 1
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
   write('  most exhausted destinations: %s', top_of(a.exhausted_dest))
   write('  most exhausted: %s', top_of(a.exhausted_by))
   local now = now_ms()
   for key, t in pairs(last_fail) do
      if now - t >= REPEAT_MS then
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
