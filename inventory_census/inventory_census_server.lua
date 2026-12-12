-- Inventory Census: diagnostics only, changes no game state.
--
-- Every item a town owns counts toward its item limit
-- (max(150 x citizens, 1200)): items in storage, on the ground, carried or
-- worn, and placed furniture, doors, windows, chests and workbenches. Walls
-- and floors are not items. This counts a town's items by where they are, so
-- we can see how much of the limit placed things take:
--    [inventory_census] player_1: 4498 items (limit 4500) | placed_other 1210 (wood 640) top: ... | ...
-- Categories:
--   stored_stockpile / stored_public / stored_private  in a stockpile, a public container, or private storage (backpacks)
--   equipped     worn by a unit
--   carried      held by a unit
--   placed_storage / placed_workshop / placed_other    placed root form of a placeable item, in the world
--   ground       loose in the world (not placed, not stored)
--   other        none of the above (out of world, not stored)
-- Also counts partly used stacks (e.g. logs with fewer than max stacks), and
-- estimates how many item slots merging the partly used stacks of the same
-- item and quality would free, for stacks on the ground or in public storage
-- (each partly used stack counts toward the item limit as a whole item).
-- Runs 2 minutes after load, then every 15 minutes.

local FIRST_DELAY_MS = 2 * 60 * 1000
local INTERVAL_MS = 15 * 60 * 1000
local TOP = 6

inventory_census = {}

local entity_forms_lib   -- loaded on first use, see run()

local function write(format, ...)
   radiant.log.write('inventory_census', 0, '[inventory_census] ' .. format, ...)
end

local function has_material(uri, material)
   local data = stonehearth.catalog:get_catalog_data(uri)
   local materials = data and data.materials
   if type(materials) == 'string' then
      return (' ' .. materials .. ' '):find(' ' .. material .. ' ', 1, true) ~= nil
   elseif type(materials) == 'table' then
      for _, m in pairs(materials) do
         if m == material then
            return true
         end
      end
   end
   return false
end

local function classify(inventory, item)
   local container = inventory:container_for(item)
   if container and container:is_valid() then
      if container:get_component('stonehearth:stockpile') then
         return 'stored_stockpile'
      end
      local sc = container:get_component('stonehearth:storage')
      if sc and sc:is_public() then
         return 'stored_public'
      end
      return 'stored_private'
   end
   local ep = item:get_component('stonehearth:equipment_piece')
   local owner = ep and ep:get_owner()
   if owner and owner:is_valid() then
      return 'equipped'
   end
   local parent = radiant.entities.get_parent(item)
   if parent and parent:is_valid() and parent:get_component('stonehearth:ai') then
      return 'carried'
   end
   local in_world = radiant.entities.get_world_grid_location(item) ~= nil
   local root, iconic = entity_forms_lib.get_forms(item)
   if root and item == root and in_world then
      if item:get_component('stonehearth:storage') then
         return 'placed_storage'
      elseif item:get_component('stonehearth:workshop') then
         return 'placed_workshop'
      end
      return 'placed_other'
   end
   if in_world then
      return 'ground'
   end
   return 'other'
end

local ORDER = { 'placed_other', 'placed_storage', 'placed_workshop', 'stored_stockpile', 'stored_public',
                'stored_private', 'ground', 'carried', 'equipped', 'other' }

local function top_of(map)
   local list = {}
   for uri, n in pairs(map) do
      list[#list + 1] = { uri = uri, n = n }
   end
   table.sort(list, function(a, b) return a.n > b.n end)
   local parts = {}
   for i = 1, math.min(TOP, #list) do
      parts[#parts + 1] = string.format('%s %d', list[i].uri, list[i].n)
   end
   return table.concat(parts, ', ')
end

local function census(player_id, inventory)
   local total, invalid = 0, 0
   local count, wood, uris = {}, {}, {}
   local partial, partial_uris = 0, {}
   local MERGEABLE = { ground = true, stored_public = true, stored_stockpile = true }
   local merge = {}   -- uri#quality -> { uri, n, sum, max }
   for _, cat in ipairs(ORDER) do
      count[cat], wood[cat], uris[cat] = 0, 0, {}
   end

   -- Stockpiles as they see themselves, to cross-check the per-item view.
   local stockpiles, stockpile_items = {}, 0
   local ok_sp, all_sp = pcall(function() return inventory:get_all_stockpiles() end)
   for _, sp in pairs(ok_sp and all_sp or {}) do
      if sp and sp:is_valid() then
         local spc = sp:get_component('stonehearth:stockpile')
         local sc = sp:get_component('stonehearth:storage')
         if spc then
            stockpiles[#stockpiles + 1] = spc
         end
         if sc and sc.get_num_items then
            stockpile_items = stockpile_items + (sc:get_num_items() or 0)
         end
      end
   end
   local ground_in_stockpile = 0

   for _, item in pairs(inventory:get_all_items()) do
      total = total + 1
      if not item or not item:is_valid() then
         invalid = invalid + 1
      else
         local uri = item:get_uri()
         local ok, cat = pcall(classify, inventory, item)
         if not ok then
            cat = 'other'
         end
         if cat == 'ground' then
            for _, spc in ipairs(stockpiles) do
               local inside_ok, inside = pcall(spc.bounds_contain, spc, item)
               if inside_ok and inside then
                  ground_in_stockpile = ground_in_stockpile + 1
                  break
               end
            end
         end
         count[cat] = count[cat] + 1
         uris[cat][uri] = (uris[cat][uri] or 0) + 1
         if has_material(uri, 'wood') then
            wood[cat] = wood[cat] + 1
         end
         local stacks = item:get_component('stonehearth:stacks')
         if stacks and stacks:get_stacks() < stacks:get_max_stacks() then
            partial = partial + 1
            partial_uris[uri] = (partial_uris[uri] or 0) + 1
            if MERGEABLE[cat] then
               local okq, q = pcall(function() return item:get_component('stonehearth:item_quality'):get_quality() end)
               local key = uri .. '#' .. tostring(okq and q or 1)
               local m = merge[key]
               if not m then
                  m = { uri = uri, n = 0, sum = 0, max = stacks:get_max_stacks() }
                  merge[key] = m
               end
               m.n = m.n + 1
               m.sum = m.sum + stacks:get_stacks()
            end
         end
      end
   end
   write('%s: %d items (item_count %s, limit %s), invalid %d, wood total %d', player_id, total,
         tostring(inventory:item_count()), tostring(inventory:get_capacity()), invalid,
         (function() local w = 0 for _, n in pairs(wood) do w = w + n end return w end)())
   for _, cat in ipairs(ORDER) do
      if count[cat] > 0 then
         write('  %s %d (wood %d) top: %s', cat, count[cat], wood[cat], top_of(uris[cat]))
      end
   end
   write('  partly used stacks %d top: %s', partial, top_of(partial_uris))
   local freed, mergeable, kinds, freed_uris = 0, 0, 0, {}
   for _, m in pairs(merge) do
      local keep = math.ceil(m.sum / math.max(1, m.max))
      local f = m.n - keep
      mergeable = mergeable + m.n
      kinds = kinds + 1
      if f > 0 then
         freed = freed + f
         freed_uris[m.uri] = (freed_uris[m.uri] or 0) + f
      end
   end
   write('  merging partly used stacks on the ground and in public storage would free %d item slots (%d partly used stacks of %d kinds); most: %s',
         freed, mergeable, kinds, top_of(freed_uris))

   -- Public storage space: are items on the ground because there is nowhere to put them?
   local public, full, used, capacity, unlimited = 0, 0, 0, 0, 0
   local ok_ps, all_ps = pcall(function() return inventory:get_all_public_storage() end)
   for _, st in pairs(ok_ps and all_ps or {}) do
      local sc = st and st:is_valid() and st:get_component('stonehearth:storage')
      if sc then
         public = public + 1
         if sc:is_full() then
            full = full + 1
         end
         used = used + (sc:get_num_items() or 0)
         local cap = sc:get_capacity()
         if type(cap) == 'number' and cap < 1e6 then
            capacity = capacity + cap
         else
            unlimited = unlimited + 1
         end
      end
   end
   write('  stockpiles %d holding %d items by their own count; ground items inside a stockpile %d',
         #stockpiles, stockpile_items, ground_in_stockpile)
   write('  public storage: %d containers, %d full, %d items in %d slots (+%d unlimited)',
         public, full, used, capacity, unlimited)
end

local function run()
   if not entity_forms_lib then
      local ok, lib = pcall(require, 'stonehearth.lib.entity_forms.entity_forms_lib')
      if not ok then
         ok, lib = pcall(radiant.mods.require, 'stonehearth.lib.entity_forms.entity_forms_lib')
      end
      if not ok or type(lib) ~= 'table' then
         write('entity_forms_lib not found: %s', tostring(lib))
         return
      end
      entity_forms_lib = lib
   end
   local service = stonehearth.inventory
   local inventories = service and service._sv and service._sv.inventories
   if type(inventories) ~= 'table' then
      write('no inventories found')
      return
   end
   for player_id, inventory in pairs(inventories) do
      local ok, err = pcall(function()
            if inventory and inventory.get_all_items and next(inventory:get_all_items()) then
               census(player_id, inventory)
            end
         end)
      if not ok then
         write('%s: census failed: %s', tostring(player_id), tostring(err))
      end
   end
end

radiant.events.listen(inventory_census, 'radiant:init', function()
      write('started, first census in %d s', FIRST_DELAY_MS / 1000)
      radiant.set_realtime_timer('inventory_census first', FIRST_DELAY_MS, function()
            run()
            radiant.set_realtime_interval('inventory_census', INTERVAL_MS, run)
         end)
   end)

return inventory_census
