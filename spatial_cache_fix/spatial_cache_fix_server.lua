-- Spatial Cache Fix
--
-- Each new filter function given to AiService:create_spatial_cache makes the
-- engine create a spatial cache that is never destroyed. Its filler job hears
-- about every move of every mob and keeps a change queue (~53 KB), so a caller
-- that builds a fresh closure per call leaks memory, and CPU on every move.
--
-- spatial_cache_probe counted 2000 new caches in 21 min at 4x, 87% from two
-- callers in ACE (Workshop build of 2026-12-08):
--   'NearbyItemSearch'    restock_director wraps the storage filter in a new
--                         best_filter_fn closure for every restock errand
--   'find harvest layer'  HarvestField:start_thinking builds a new filter on
--                         every think
-- plus 'restock_director': its key is tostring(self), and ACE's watchdog
-- rebuilds a "stuck" director every 30 game minutes.
-- ACE fixed the restock part on GitHub on 2026-12-09 (commit 375d2ca1, not on
-- the Workshop yet); the harvest field one is still open.
--
-- Each patch first checks that it sees the leaking code and otherwise leaves
-- it alone, so on a fixed ACE it does nothing:
--  1. harvest field: ACE's start_thinking still runs, but its filter is kept
--     once per owner (filter_from_key) and reused. The closure captures only
--     the owner, which is checked before patching.
--  2. NearbyItemSearch: given the old best_filter_fn, search with the shared
--     storage filter it wraps and apply the full closure to each result, so
--     the items chosen are the same.
--  3. RestockDirector: tostring(director) is 'player:type', the key ACE now
--     uses, and destroy() also drops the storage fullness listeners (both
--     from 375d2ca1).

local REPORT_MINUTES = 5

spatial_cache_fix = {}

local stats = {
   harvest_reused = 0,        -- harvest field thinks served with the shared filter
   nearby_unwrapped = 0,      -- restock searches moved onto the shared storage filter
   nearby_rejected = 0,       -- results the full best_filter_fn turned down
   directors_created = 0,     -- RestockDirector instances (ACE watchdog reboots show here)
   listeners_dropped = 0,     -- fullness listeners released by destroy()
}
local harvest_owners = {}     -- owner -> true, filters registered so far

local function write(format, ...)
   radiant.log.write('spatial_cache_fix', 0, '[spatial_cache_fix] ' .. format, ...)
end

-- name -> { value = v } for each upvalue of fn (a wrapper, since v may be nil)
local function upvalues(fn)
   local result = {}
   if type(debug) ~= 'table' or type(debug.getupvalue) ~= 'function' then
      return nil
   end
   local i = 1
   while true do
      local name, value = debug.getupvalue(fn, i)
      if name == nil then
         break
      end
      result[name] = { value = value }
      i = i + 1
   end
   return result
end

local function count_keys(t)
   local n = 0
   for _ in pairs(t) do
      n = n + 1
   end
   return n
end

-- 1. Harvest field ------------------------------------------------------------

local function patch_harvest_field()
   local factory = radiant.mods.require('stonehearth.ai.actions.harvest_field_action')
   local HarvestField = type(factory) == 'table' and factory._base_action
   if type(HarvestField) ~= 'table' or type(HarvestField.start_thinking) ~= 'function' then
      return 'not patched: no start_thinking (vanilla gets its filter from uri_to_filter_fn, already shared)'
   end
   local original = HarvestField.start_thinking

   -- Run the original on stand-ins to see what it produces.
   local function sample(owner)
      local out
      local fake_ai = { set_think_output = function(_, o) out = o end }
      local fake_entity = { get_player_id = function() return owner end }
      original(HarvestField, fake_ai, fake_entity, {})
      return out
   end
   local ok, a = pcall(sample, 'spatial_cache_fix_owner')
   local ok2, b = pcall(sample, 'spatial_cache_fix_owner')
   if not ok or not ok2 then
      return 'not patched: unknown start_thinking (' .. tostring(ok and b or a) .. ')'
   end
   if type(a) ~= 'table' or type(a.filter_fn) ~= 'function' or type(b) ~= 'table' then
      return 'not patched: start_thinking gives no filter_fn'
   end
   if a.filter_fn == b.filter_fn then
      return 'not patched: start_thinking already shares its filter'
   end
   local up = upvalues(a.filter_fn)
   if not up then
      return 'not patched: debug.getupvalue unavailable'
   end
   if count_keys(up) ~= 1 or not up.owner or up.owner.value ~= 'spatial_cache_fix_owner' then
      local names = {}
      for name in pairs(up) do
         names[#names + 1] = name
      end
      return 'not patched: filter captures more than the owner (' .. table.concat(names, ', ') .. ')'
   end

   function HarvestField:start_thinking(ai, entity, args)
      local out
      -- Pass everything else through to the real ai; keep set_think_output for us.
      local capture = setmetatable({ set_think_output = function(_, o) out = o end }, {
            __index = function(_, key)
               local value = ai[key]
               if type(value) == 'function' then
                  return function(_, ...) return value(ai, ...) end
               end
               return value
            end
         })
      original(self, capture, entity, args)
      if type(out) == 'table' and type(out.filter_fn) == 'function' then
         local owner = tostring(entity:get_player_id())
         harvest_owners[owner] = true
         out.filter_fn = stonehearth.ai:filter_from_key('spatial_cache_fix:harvest_field', owner, out.filter_fn)
         stats.harvest_reused = stats.harvest_reused + 1
      end
      if out ~= nil then
         ai:set_think_output(out)
      end
   end
   return 'patched'
end

-- 2. NearbyItemSearch -----------------------------------------------------------

-- The old restock_director builds, per errand:
--    local best_filter_fn = function(item)
--       if self:_is_higher_priority_for_item(item, search_src_entity, storage_priority) then
--          return filter_fn(item)
--       ...
-- where filter_fn is the storage filter shared through filter_from_key.
local function shared_filter_of(filter_fn)
   if type(filter_fn) ~= 'function' then
      return nil
   end
   local up = upvalues(filter_fn)
   if up and up.storage_priority and up.search_src_entity and up.filter_fn
         and type(up.filter_fn.value) == 'function' then
      return up.filter_fn.value
   end
   return nil
end

local function patch_nearby_item_search()
   local NearbyItemSearch = radiant.mods.require('stonehearth.services.server.inventory.nearby_item_search')
   if type(NearbyItemSearch) ~= 'table' or type(NearbyItemSearch.__init) ~= 'function'
         or type(NearbyItemSearch._add_result) ~= 'function' then
      return 'not patched: NearbyItemSearch not found'
   end
   if not upvalues(NearbyItemSearch.__init) then
      return 'not patched: debug.getupvalue unavailable'
   end
   local original_init = NearbyItemSearch.__init
   local original_add_result = NearbyItemSearch._add_result

   function NearbyItemSearch:__init(player_id, src_entity, filter_fn, ...)
      local shared = shared_filter_of(filter_fn)
      if shared then
         self._spatial_cache_fix_full_filter = filter_fn
         filter_fn = shared
         stats.nearby_unwrapped = stats.nearby_unwrapped + 1
      end
      return original_init(self, player_id, src_entity, filter_fn, ...)
   end

   function NearbyItemSearch:_add_result(item)
      local full = self._spatial_cache_fix_full_filter
      if full and not full(item) then
         stats.nearby_rejected = stats.nearby_rejected + 1
         return false
      end
      return original_add_result(self, item)
   end
   return 'patched'
end

-- 3. RestockDirector ----------------------------------------------------------

local function patch_restock_director()
   local RestockDirector = radiant.mods.require('stonehearth.services.server.inventory.restock_director')
   if type(RestockDirector) ~= 'table' or type(RestockDirector.__init) ~= 'function'
         or type(RestockDirector.destroy) ~= 'function' then
      return 'not patched: RestockDirector not found'
   end
   if rawget(RestockDirector, '__tostring') ~= nil then
      return 'not patched: RestockDirector already has __tostring'
   end

   -- Instances use the class as their metatable (radiant.class), so this is
   -- what tostring(self) in RestockDirector:__init returns. _player_id and
   -- _director_name are set before the key is taken.
   RestockDirector.__tostring = function(self)
      local player_id, name = rawget(self, '_player_id'), rawget(self, '_director_name')
      if player_id ~= nil and name ~= nil then
         return tostring(player_id) .. ':' .. tostring(name)
      end
      local mt = getmetatable(self)
      setmetatable(self, nil)
      local plain = tostring(self)
      setmetatable(self, mt)
      return plain
   end

   local original_init = RestockDirector.__init
   function RestockDirector:__init(...)
      stats.directors_created = stats.directors_created + 1
      return original_init(self, ...)
   end

   local original_destroy = RestockDirector.destroy
   function RestockDirector:destroy(...)
      local result = original_destroy(self, ...)
      local by_filter = rawget(self, '_storages_by_filter')
      if type(by_filter) == 'table' then
         for _, entry in pairs(by_filter) do
            if type(entry) == 'table' and type(entry.fullness_listeners) == 'table' then
               for _, listener in pairs(entry.fullness_listeners) do
                  listener:destroy()
                  stats.listeners_dropped = stats.listeners_dropped + 1
               end
               entry.fullness_listeners = {}
            end
         end
         self._storages_by_filter = {}
      end
      return result
   end
   return 'patched'
end

-- Startup -----------------------------------------------------------------------

local function run_patch(name, fn)
   local ok, result = pcall(fn)
   if not ok then
      result = 'not patched: ' .. tostring(result)
   end
   write('%s: %s', name, tostring(result))
end

-- Fires after stonehearth's own 'radiant:init' handler has created the services
-- (harvest_field_action reads stonehearth.farming when it is loaded).
radiant.events.listen(spatial_cache_fix, 'radiant:init', function()
      run_patch('harvest field', patch_harvest_field)
      run_patch('nearby item search', patch_nearby_item_search)
      run_patch('restock director', patch_restock_director)
      radiant.set_realtime_interval('spatial_cache_fix report', REPORT_MINUTES * 60 * 1000, function()
            write('last %dm: harvest thinks on shared filter %d (owners %d), restock searches on shared filter %d (results rejected %d), restock directors created %d, fullness listeners dropped %d',
                  REPORT_MINUTES, stats.harvest_reused, count_keys(harvest_owners), stats.nearby_unwrapped,
                  stats.nearby_rejected, stats.directors_created, stats.listeners_dropped)
            for key in pairs(stats) do
               stats[key] = 0
            end
         end)
   end)

return spatial_cache_fix
