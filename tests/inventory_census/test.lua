-- inventory_census on stub entities, Lua 5.1, no debug library. Global: MOD_FILE.
debug = nil
local log, timers, inits = {}, {}, {}
local function entity(id, uri, comps, opts)
   opts = opts or {}
   local e = { id = id, uri = uri, comps = comps or {}, loc = opts.loc, parent = opts.parent }
   function e:get_id() return self.id end
   function e:get_uri() return self.uri end
   function e:is_valid() return true end
   function e:get_component(n) return self.comps[n] end
   return e
end
local unit = entity(1, 'hearthling', { ['stonehearth:ai'] = {} }, { loc = {} })
local stockpile = entity(2, 'stockpile', {
   ['stonehearth:stockpile'] = { bounds_contain = function(_, e) return e:get_id() == 16 end },
   ['stonehearth:storage'] = { is_public = function() return true end, get_num_items = function() return 2 end,
                               is_full = function() return false end, get_capacity = function() return nil end } })
local chest = entity(3, 'chest', { ['stonehearth:storage'] = { is_public = function() return true end, get_num_items = function() return 1 end,
                                   is_full = function() return true end, get_capacity = function() return 8 end },
                                   ['stonehearth:entity_forms'] = {} }, { loc = {} })
local backpack = entity(4, 'backpack', { ['stonehearth:storage'] = { is_public = function() return false end } })
local items, container = {}, {}
local function add(e, c) items[e:get_id()] = e; container[e:get_id()] = c end
local function stacks(n, max) return { get_stacks = function() return n end, get_max_stacks = function() return max end } end
add(entity(10, 'oak_log', { ['stonehearth:stacks'] = stacks(60, 60) }), stockpile)
add(entity(11, 'oak_log', { ['stonehearth:stacks'] = stacks(12, 60) }), stockpile)
add(entity(12, 'bread', {}), chest)
add(entity(13, 'berry', {}), backpack)
add(chest)                                                                                -- placed chest
add(entity(14, 'workbench', { ['stonehearth:entity_forms'] = {}, ['stonehearth:workshop'] = {} }, { loc = {} }))
add(entity(15, 'wooden_door', { ['stonehearth:entity_forms'] = {} }, { loc = {} }))
add(entity(16, 'oak_log', {}, { loc = {} }))                                               -- on the ground
add(entity(17, 'oak_log', {}, { parent = unit }))                                          -- carried
add(entity(18, 'sword', { ['stonehearth:equipment_piece'] = { get_owner = function() return unit end } }, { parent = unit }))
add(entity(19, 'wooden_bed_iconic', { ['stonehearth:iconic_form'] = {} }))                 -- out of world, not stored
add(entity(20, 'wheat_bale', { ['stonehearth:stacks'] = stacks(3, 10) }, { loc = {} }))     -- partly used, on the ground
add(entity(21, 'wheat_bale', { ['stonehearth:stacks'] = stacks(4, 10) }, { loc = {} }))
add(entity(22, 'wheat_bale', { ['stonehearth:stacks'] = stacks(5, 10) }), chest)          -- partly used, in a chest
add(entity(23, 'wheat_bale', { ['stonehearth:stacks'] = stacks(2, 10) }), backpack)       -- private: not merged
local wood = { oak_log = true, wooden_door = true, chest = true, workbench = true, wooden_bed_iconic = true }
local inventory = {
   get_all_items = function() return items end,
   container_for = function(_, e) return container[e:get_id()] end,
   item_count = function() return 11 end,
   get_capacity = function() return 4500 end,
   get_all_stockpiles = function() return { [2] = stockpile } end,
   get_all_public_storage = function() return { [2] = stockpile, [3] = chest } end,
}
stonehearth = {
   inventory = { _sv = { inventories = { player_1 = inventory, npc = { get_all_items = function() return {} end } } } },
   catalog = { get_catalog_data = function(_, uri) return { materials = wood[uri] and 'wood resource' or 'food' } end },
}
radiant = {
   log = { write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end },
   events = { listen = function(_, ev, fn) inits[#inits + 1] = fn end },
   set_realtime_timer = function(_, _, fn) timers[#timers + 1] = fn end,
   set_realtime_interval = function() end,
   entities = {
      get_parent = function(e) return e.parent end,
      get_world_grid_location = function(e) return e.loc end,
   },
   mods = { require = function() error('no') end },
}
require = function(path)
   assert(path == 'stonehearth.lib.entity_forms.entity_forms_lib', path)
   return { get_forms = function(e)
      if e:get_component('stonehearth:entity_forms') then return e, nil end
      return nil
   end }
end
assert(loadfile(MOD_FILE))()
for _, f in ipairs(inits) do f() end
timers[1]()
for _, l in ipairs(log) do print(l) end
local all = table.concat(log, '\n')
local want = {
   'player_1: 15 items (item_count 11, limit 4500), invalid 0, wood total 8',
   'placed_other 1 (wood 1) top: wooden_door 1', 'placed_storage 1 (wood 1)', 'placed_workshop 1 (wood 1)',
   'stored_stockpile 2 (wood 2) top: oak_log 2', 'stored_public 2 (wood 0)', 'stored_private 2 (wood 0)',
   'ground 3 (wood 1)', 'carried 1 (wood 1)', 'equipped 1 (wood 0) top: sword 1', 'other 1 (wood 1) top: wooden_bed_iconic 1',
   'partly used stacks 5 top: wheat_bale 4, oak_log 1',
   -- wheat 3+4+5 = 12 of 10 per stack in 3 stacks -> 2 stacks, 1 slot freed; the backpack one is private
   'merging partly used stacks on the ground and in public storage would free 1 item slots (4 partly used stacks of 2 kinds); most: wheat_bale 1',
   'stockpiles 1 holding 2 items by their own count; ground items inside a stockpile 1',
   'public storage: 2 containers, 1 full, 3 items in 8 slots (+1 unlimited)',
}
local failed = 0
for _, w in ipairs(want) do
   if not all:find(w, 1, true) then failed = failed + 1 print('MISSING: ' .. w) end
end
if all:find('npc:', 1, true) then failed = failed + 1 print('empty inventory should be skipped') end
print(failed == 0 and 'PASS' or ('FAIL ' .. failed))
return failed
