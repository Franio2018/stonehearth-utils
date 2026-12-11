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

radiant.events.listen(path_probe, 'radiant:init', function()
      write('started (%s), report every %dm', status, REPORT_MINUTES)
      radiant.set_realtime_interval('path_probe report', REPORT_MINUTES * 60 * 1000, function()
            local ok, err = pcall(report)
            if not ok then
               write('report failed: %s', tostring(err))
            end
         end)
   end)

return path_probe
