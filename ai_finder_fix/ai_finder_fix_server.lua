-- AI Finder Fix
--
-- 'find reachable entity type anywhere' (vanilla and ACE's override) starts two
-- item finders at once, one for the ground and one for public storage, and
-- both call ai:set_think_output() when they find something. Once one has
-- answered, the other keeps pathfinding for nothing until the action stops
-- thinking, and when it also finds something the AI logs
--    duplicate "set_think_output" in state ready
-- This makes the first answer stop the other finder. The answer the AI gets
-- is the same; only the wasted search is dropped.

local REPORT_MINUTES = 5

ai_finder_fix = {}

local answered, cancelled = 0, 0

local function write(format, ...)
   radiant.log.write('ai_finder_fix', 0, '[ai_finder_fix] ' .. format, ...)
end

local function patch()
   local ok, Freta = pcall(radiant.mods.require, 'stonehearth.ai.actions.find_reachable_entity_type_anywhere')
   if not ok or not Freta or not Freta.start_thinking then
      write('action not found, nothing changed')
      return
   end

   local NO_MATERIAL = stonehearth.constants.construction.NO_MATERIAL
   local NONE, STORAGE, GROUND = 0, 1, 2

   local function make_storage_filter_fn(args_filter_fn)
      return function(entity)
            local storage = entity:get('stonehearth:storage')
            if not storage or entity:get('stonehearth:stockpile') or not storage:is_public() then
               return false
            end
            if storage.storage_contains_filter_fn then   -- ACE's cached lookup
               return storage:storage_contains_filter_fn(args_filter_fn)
            end
            local ai_service = stonehearth.ai
            for _, item in pairs(storage:get_items()) do
               if ai_service:fast_call_filter_fn(args_filter_fn, item) then
                  return true
               end
            end
            return false
         end
   end

   local function matches(filter_fn, item)
      if filter_fn(item) then
         return true
      end
      local iconic_form = item:get('stonehearth:iconic_form')
      return iconic_form and filter_fn(iconic_form:get_root_entity()) and true or false
   end

   function Freta:start_thinking(ai, entity, args)
      self._ai = ai
      self._description = args.description
      self._filter_fn = args.filter_fn
      self._location = ai.CURRENT.location
      self._exhausted = NONE
      self._answered = false

      if not self._location or args.material == NO_MATERIAL then
         ai:set_think_output({})
         return
      end

      local carried_item = ai.CURRENT.carrying
      if carried_item and matches(self._filter_fn, carried_item) then
         ai:set_think_output({})
         return
      end

      local backpack = entity:get('stonehearth:storage')
      if backpack then
         for _, item in pairs(backpack:get_items()) do
            if matches(self._filter_fn, item) then
               ai:set_think_output({})
               return
            end
         end
      end

      -- First finder to answer wins. Only the *other* finder is destroyed here:
      -- the answering one is inside its own callback, it stops by itself
      -- (found_cb returns true) and stop_thinking destroys it later.
      local function answer(other_field)
         if self._answered then
            return
         end
         self._answered = true
         answered = answered + 1
         local other = self[other_field]
         if other then
            self[other_field] = nil
            other:destroy()
            cancelled = cancelled + 1
         end
         ai:set_think_output({})
      end

      local item_finder = entity:add_component('stonehearth:item_finder')

      self._ground_if = item_finder:find_reachable_entity_type(
            self._location,
            args.filter_fn,
            function(item, flush)
               if ai.CURRENT.self_reserved[item:get_id()] then
                  return false
               end
               if not stonehearth.ai:can_acquire_ai_lease(item, entity) then
                  return false
               end
               answer('_storage_if')
               return true
            end,
            {
               description = self._description .. ' (ground)',
               owner_player_id = args.owner_player_id,
               exhausted_cb = function()
                  if self._ground_if == nil then
                     return
                  end
                  self._ground_if:destroy()
                  self._ground_if = nil
                  self:_set_exhausted(GROUND)
               end,
            })

      -- The ground finder can answer synchronously from cached results.
      if self._answered then
         return
      end

      local storage_filter_fn = stonehearth.ai:filter_from_key('stonehearth:find_reachable_entity_type_anywhere',
                                                               args.filter_fn, make_storage_filter_fn(args.filter_fn))
      self._storage_if = item_finder:find_reachable_entity_type(
            self._location,
            storage_filter_fn,
            function(storage)
               answer('_ground_if')
               return true
            end,
            {
               description = self._description .. ' (storage)',
               owner_player_id = args.owner_player_id,
               exhausted_cb = function()
                  if self._storage_if == nil then
                     return
                  end
                  self._storage_if:destroy()
                  self._storage_if = nil
                  self:_set_exhausted(STORAGE)
               end,
            })
   end

   write('patched find reachable entity type anywhere')
end

-- Fires after radiant's own 'radiant:init' handler has created the realtime clock.
radiant.events.listen(ai_finder_fix, 'radiant:init', function()
      patch()
      radiant.set_realtime_interval('ai_finder_fix report', REPORT_MINUTES * 60 * 1000, function()
            write('last %dm: %d searches answered, %d redundant finders stopped', REPORT_MINUTES, answered, cancelled)
            answered, cancelled = 0, 0
         end)
   end)

return ai_finder_fix
