-- Test harness for spatial_cache_fix against the real ACE files.
-- Globals: ACE_DIR (Workshop build 2026-12-08 == GitHub a14d0943), ACE_HEAD_DIR
-- (GitHub HEAD, with the restock fix), VANILLA_DIR, MOD_FILE.
-- Like the game's sandbox, there is no debug library while the mod runs.

local failures, checks = 0, 0
local function check(cond, msg)
   checks = checks + 1
   if not cond then
      failures = failures + 1
      print('FAIL: ' .. msg)
   else
      print('ok:   ' .. msg)
   end
end

debug = nil   -- the game's sandbox has no debug.getupvalue (radiant/lib/check_sandbox.lua)

local function new_world()
   local W = { log = {}, init_handlers = {}, intervals = {}, engine_caches = 0, cache_fns = {}, modules = {} }

   -- radiant.class, copied from radiant/modules/commons.lua
   local RADIANT_CLASS_MT = {}
   function RADIANT_CLASS_MT:__call(...)
      local obj = {}
      setmetatable(obj, self)
      obj.__classname = self.__classname
      if obj.__init then
         obj:__init(...)
      end
      return obj
   end
   local function class()
      local c = {}
      c.__index = c
      c.__class = c
      setmetatable(c, RADIANT_CLASS_MT)
      return c
   end

   local P
   P = setmetatable({}, { __index = function() return P end, __call = function() return P end })

   -- AiService pieces, copied from stonehearth/services/server/ai/ai_service.lua
   local SPATIAL_CACHES, ALL_FILTERS = {}, {}
   local ai_service = { ENTITY = P, PREV = P, CURRENT = P, NIL = P }
   function ai_service.BACK() return P end
   function ai_service.CALL() return P end
   function ai_service:filter_from_key(namespace, filter_key, filter_impl_fn)
      local ns = rawget(ALL_FILTERS, namespace)
      if not ns then
         ns = {}
         ALL_FILTERS[namespace] = ns
      end
      local filter_fn = ns[filter_key]
      if not filter_fn then
         filter_fn = filter_impl_fn
         ns[filter_key] = filter_fn
      end
      return filter_fn
   end
   function ai_service:create_spatial_cache(filter_fn, filter_key, description)
      if rawget(SPATIAL_CACHES, filter_fn) == nil then
         _radiant.sim.create_spatial_cache(filter_fn, filter_key, description)
         rawset(SPATIAL_CACHES, filter_fn, true)
      end
      return { destroy = function() end }
   end
   function ai_service:fast_call_filter_fn(filter_fn, entity)
      return filter_fn(entity)
   end
   function ai_service:create_compound_action(action_class)
      local factory = { _base_action = action_class }
      function factory:execute() return self end
      return factory
   end

   _radiant = {
      sim = {
         create_spatial_cache = function(filter_fn, filter_key, description)
            W.engine_caches = W.engine_caches + 1
            W.cache_fns[filter_key] = filter_fn
         end,
         create_item_finder = function(src, kind, description, filter_key)
            local f = {}
            function f:set_source() return self end
            function f:set_should_sort() return self end
            function f:set_max_distance() return self end
            return f
         end,
         topology = { are_connected = function() return true end },
      },
      om = { Entity = {} },
      csg = { Point3 = P },
   }

   stonehearth = {
      ai = ai_service,
      farming = { rate_field = function() return 1 end },
      personality = {},
      calendar = { set_timer = function() return { destroy = function() end } end },
      constants = { item_quality = { NORMAL = 1 } },
   }

   W.events = {}
   radiant = {
      class = class,
      size = function(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end,
      log = {
         write = function(_, _, fmt, ...) W.log[#W.log + 1] = string.format(fmt, ...) end,
         create_logger = function() return setmetatable({}, { __index = function() return function() end end }) end,
      },
      events = {
         listen = function(obj, event, fn)
            if event == 'radiant:init' then
               W.init_handlers[#W.init_handlers + 1] = fn
            end
            return { destroy = function() end }
         end,
         trigger_async = function(obj, event, arg) W.events[#W.events + 1] = event .. ' ' .. tostring(arg) end,
      },
      set_realtime_interval = function(name, ms, fn) W.intervals[#W.intervals + 1] = fn end,
      entities = {
         get_world_location = function(e) return e.location end,
         get_harvest_range = function() return 1 end,
         exists = function() return true end,
         exists_in_world = function() return true end,
         get_item_quality = function(e) return e.opts and e.opts.quality or 1 end,
      },
      terrain = { is_supported = function() return true end },
      gamestate = { now = function() return 0 end },
      mods = {
         require = function(path)
            local m = W.modules[path]
            assert(m ~= nil, 'no module ' .. path)
            return m
         end,
      },
   }

   -- the "engine" side of item searches: the test walks a list of entities
   -- and reports those passing the filter registered for the finder's key
   W.searches = {}
   local ItemSearch = class()
   function ItemSearch:__init(entity, item_finder, description, filter_key)
      self.filter_key = filter_key
      W.searches[#W.searches + 1] = self
   end
   function ItemSearch:add_found_cb(cb) self.found_cb = cb return self end
   function ItemSearch:add_exhausted_cb(cb) self.exhausted_cb = cb return self end
   function ItemSearch:destroy() self.destroyed = true end

   local rd_constants = setmetatable({ MAX_EXTRA_ITEMS = MAX_EXTRA or 1 }, { __index = function() return 1 end })
   local constants = {
      inventory = { MAX_SIGNIFICANT_PATH_LENGTH = 10, MAX_COUNT_FOR_NOVEL_ITEMS = 1, MIN_COUNT_FOR_PLENTIFUL_ITEMS = 5,
                    restock_director = rd_constants },
      ai = { RESERVATION_LEASE_NAME = 'lease' },
   }
   require = function(path)
      if path == 'stonehearth.components.item_finder.item_search' then
         return ItemSearch
      elseif path == 'stonehearth.services.server.inventory.nearby_item_search' then
         return W.modules[path]
      elseif path == 'stonehearth.constants' then
         return constants
      elseif path == 'stonehearth.components.material.material' then
         return class()
      end
      error('unexpected require ' .. path)
   end
   return W
end

local function load_module(path)
   return assert(loadfile(path))()
end

local function load_ace(W, dir, restock)
   W.modules['stonehearth.ai.actions.harvest_field_action'] = load_module(dir .. '/harvest_field_action.lua')
   W.modules['stonehearth.services.server.inventory.nearby_item_search'] = load_module(dir .. '/nearby_item_search.lua')
   W.modules['stonehearth.services.server.inventory.restock_director'] = restock or load_module(dir .. '/restock_director.lua')
end

local function start_mod(W)
   W.log = {}
   load_module(MOD_FILE)
   for _, fn in ipairs(W.init_handlers) do
      fn()
   end
end

local function log_has(W, text)
   for _, line in ipairs(W.log) do
      if line:find(text, 1, true) then
         return line
      end
   end
   return nil
end

local function make_item(id, opts)
   local item = { id = id, opts = opts, location = opts.location }
   function item:get_id() return self.id end
   function item:is_valid() return true end
   function item:get_player_id() return self.opts.owner end
   function item:get_uri() return self.opts.uri end
   function item:get_component(name)
      if name == 'stonehearth:farmer_field_layer' and self.opts.field then
         local field = self.opts.field
         return { get_farmer_field = function() return field end }
      end
      if name == 'stonehearth:storage' and self.opts.storage then
         return self.opts.storage
      end
      return nil
   end
   item.get = item.get_component
   return item
end

local function field(enabled)
   return { is_harvest_enabled = function() return enabled end }
end

---------------------------------------------------------------------------------
print('== 1. harvest field (ACE Workshop build)')
do
   local W = new_world()
   load_ace(W, ACE_DIR)
   local HarvestField = W.modules['stonehearth.ai.actions.harvest_field_action']._base_action

   local function think(owner, entity_id)
      local out
      local ai = { set_think_output = function(_, o) out = o end }
      local farmer = { get_player_id = function() return owner end, get_id = function() return entity_id end }
      HarvestField.start_thinking({}, ai, farmer, {})
      stonehearth.ai:create_spatial_cache(out.filter_fn, tostring(out.filter_fn), 'find harvest layer')  -- as stonehearth:item_finder does
      return out.filter_fn
   end

   for i = 1, 50 do think('player_1', i) end
   check(W.engine_caches == 50, 'unpatched: 50 thinks -> 50 engine caches (got ' .. W.engine_caches .. ')')

   local items = {
      make_item(1, { owner = 'player_1', uri = 'stonehearth:farmer:field_layer:harvestable', field = field(true) }),
      make_item(2, { owner = 'player_1', uri = 'stonehearth:farmer:field_layer:harvestable', field = field(false) }),
      make_item(3, { owner = 'player_2', uri = 'stonehearth:farmer:field_layer:harvestable', field = field(true) }),
      make_item(4, { owner = 'player_1', uri = 'stonehearth:farmer:field_layer:plantable', field = field(true) }),
      make_item(5, { owner = 'player_1', uri = 'stonehearth:farmer:field_layer:harvestable' }),
   }
   local function results(fn)
      local r = {}
      for i, item in ipairs(items) do r[i] = tostring(fn(item) and true or false) end
      return table.concat(r, ',')
   end
   local expected = { player_1 = results(think('player_1', 1)), player_2 = results(think('player_2', 1)) }

   start_mod(W)
   check(log_has(W, 'harvest field: patched'), 'mod log: ' .. tostring(log_has(W, 'harvest field')))
   W.engine_caches = 0
   local f1 = think('player_1', 1)
   local same = true
   for i = 2, 50 do
      same = same and think('player_1', i) == f1
   end
   check(same, 'patched: 50 thinks by different player_1 farmers reuse one filter')
   local g = think('player_2', 7)
   check(g ~= f1, 'patched: player_2 gets its own filter')
   check(W.engine_caches == 2, 'patched: 51 thinks by 2 owners -> 2 engine caches (got ' .. W.engine_caches .. ')')
   check(results(f1) == expected.player_1, 'patched filter for player_1 gives ACE results ' .. expected.player_1 .. ' (got ' .. results(f1) .. ')')
   check(results(g) == expected.player_2, 'patched filter for player_2 gives ACE results ' .. expected.player_2 .. ' (got ' .. results(g) .. ')')

   local seen
   local ai = { set_think_output = function(self, o) seen = { self = self, o = o } end }
   HarvestField.start_thinking({}, ai, { get_player_id = function() return 'player_1' end }, {})
   check(seen and seen.self == ai and seen.o.filter_fn == f1, 'patched: the real ai:set_think_output gets the shared filter')

   W.intervals[1]()
   check(log_has(W, 'harvest thinks on shared filter 52 (owners 2)'), 'report: ' .. tostring(log_has(W, 'last 5m')))
end

print('== 1b. harvest field: other shapes are left alone')
do
   local W = new_world()
   load_ace(W, ACE_DIR)
   W.modules['stonehearth.ai.actions.harvest_field_action'] = load_module(VANILLA_DIR .. '/harvest_field_action.lua')
   start_mod(W)
   check(log_has(W, 'harvest field: not patched: no start_thinking'), 'vanilla: ' .. tostring(log_has(W, 'harvest field')))

   -- a fixed version that already shares its filter
   W = new_world()
   load_ace(W, ACE_DIR)
   local Fixed = { start_thinking = function(self, ai, entity)
         local owner = entity:get_player_id()
         ai:set_think_output({ filter_fn = stonehearth.ai:filter_from_key('x', owner, function(item) return item:get_player_id() == owner end) })
      end }
   W.modules['stonehearth.ai.actions.harvest_field_action'] = { _base_action = Fixed }
   start_mod(W)
   check(log_has(W, 'harvest field: not patched: start_thinking already shares its filter'), 'already shared: ' .. tostring(log_has(W, 'harvest field')))

   -- a version whose filter also depends on the farmer
   W = new_world()
   load_ace(W, ACE_DIR)
   local PerFarmer = { start_thinking = function(self, ai, entity)
         local owner, id = entity:get_player_id(), entity:get_id()
         ai:set_think_output({ filter_fn = function(item) return item:get_player_id() == owner and (item:get_id() + id) % 2 == 0 end })
      end }
   W.modules['stonehearth.ai.actions.harvest_field_action'] = { _base_action = PerFarmer }
   start_mod(W)
   check(log_has(W, 'harvest field: not patched: filters of two farmers of one owner differ'), 'per farmer: ' .. tostring(log_has(W, 'harvest field')))
   check(W.modules['stonehearth.ai.actions.harvest_field_action']._base_action.start_thinking == PerFarmer.start_thinking, 'per farmer: start_thinking untouched')
end

---------------------------------------------------------------------------------
-- 2. Restock errands through the real RestockDirector:_generate_next_errand.
local function run_errands(dir, patched, max_extra)
   local W = new_world()
   load_ace(W, dir)
   local RD = W.modules['stonehearth.services.server.inventory.restock_director']

   -- world: wood/stone at varying input bin priority on the ground, plus a public chest
   local function is_wood(item) return item.opts.kind == 'wood' end
   local storage_filter = stonehearth.ai:filter_from_key('stonehearth:restock_director', 'player_1/filter:+wood', is_wood)
   local items, ground, chest_items = {}, {}, {}
   local id = 100
   for _, kind in ipairs({ 'wood', 'stone' }) do
      for prio = 0, 2 do
         for _ = 1, 2 do
            id = id + 1
            local it = make_item(id, { kind = kind, prio = prio, location = { x = id } })
            items[#items + 1] = it
            ground[#ground + 1] = it
         end
      end
   end
   for prio = 0, 2 do
      id = id + 1
      chest_items[#chest_items + 1] = make_item(id, { kind = 'wood', prio = prio })
   end
   local chest_storage = {
      is_public = function() return true end,
      is_empty = function() return false end,
      eval_best_passing_item = function(_, filter_fn, cb)
         for _, item in ipairs(chest_items) do
            if filter_fn(item) and cb(item:get_id(), item) then return end
         end
      end,
   }
   local chest = make_item(99, { location = { x = 99 }, storage = chest_storage })
   local target_storage_comp = {
      get_input_bin_priority = function() return 1 end,
      get_prioritize_restocking_high_quality = function() return false end,
      reserve_space = function() return { destroy = function() end } end,
   }
   local target_storage = make_item(98, { location = { x = 98 }, storage = target_storage_comp })

   -- the parts of the director around _generate_next_errand
   local errand_no = 0
   RD._get_next_restockable_item = function(self)
      errand_no = errand_no + 1
      return items[1 + (errand_no % #items)], target_storage, storage_filter
   end
   RD._get_max_errands = function() return 100000 end
   RD._is_higher_priority_for_item = function(self, item, src, priority) return item.opts.prio > priority end
   RD._rate_errand = function() return 1 end
   RD._mark_ready_to_generate_new_errands = function() end
   RD._request_process_failed_items = function() end

   if patched then
      start_mod(W)
   end

   local director = setmetatable({
      _player_id = 'player_1', _director_name = 'RESTOCK', _storages_by_filter = { k = {} }, _errands = {}, _failed_items = {},
      _covered_items = {}, _current_errand_id = 1, _storage_filters = {},
      _inventory = { container_for = function() return nil end },
      _is_restockable_predicate = stonehearth.ai:filter_from_key('restock_director', 'player_1:RESTOCK', function() return true end),
   }, RD)

   local function engine_run(search, world)
      local fn = W.cache_fns[search.filter_key]
      assert(fn, 'no engine cache for key ' .. tostring(search.filter_key))
      for _, it in ipairs(world) do
         if not search.destroyed and fn(it) and search.found_cb(it) then break end
      end
      if not search.destroyed and search.exhausted_cb then search.exhausted_cb() end
   end

   for _ = 1, 40 do
      W.searches = {}
      director._covered_items = {}   -- let every errand see the same world
      director:_generate_next_errand()
      if W.searches[1] then engine_run(W.searches[1], ground) end
      if W.searches[2] then engine_run(W.searches[2], { chest }) end
   end
   local picked = {}
   for errand_id = 1, 40 do
      local e = director._errands[errand_id]
      local ids = {}
      for _, it in ipairs(e and e.extra_items or {}) do ids[#ids + 1] = it:get_id() end
      picked[#picked + 1] = e and (e.main_item:get_id() .. ':' .. table.concat(ids, ' ')) or 'none'
   end
   return W, table.concat(picked, ' | '), director
end

for _, max_extra in ipairs({ 2, 20 }) do
   MAX_EXTRA = max_extra
   print('== 2. restock errands, ACE Workshop build, MAX_EXTRA_ITEMS=' .. max_extra .. ' (real _generate_next_errand + NearbyItemSearch)')
   local W0, before = run_errands(ACE_DIR, false)
   local W1, after = run_errands(ACE_DIR, true)
   check(log_has(W1, 'nearby item search: patched'), 'mod log: ' .. tostring(log_has(W1, 'nearby item search')))
   check(W0.engine_caches >= 40, 'unpatched: 40 errands -> ' .. W0.engine_caches .. ' engine caches')
   check(W1.engine_caches <= 2, 'patched: 40 errands -> ' .. W1.engine_caches .. ' engine caches (storage filter + nonempty storage)')
   check(before == after, 'patched errands pick the same items: ' .. before:sub(1, 100))
   if before ~= after then
      print('  before: ' .. before)
      print('  after:  ' .. after)
   end
   W1.intervals[1]()
   check(log_has(W1, 'restock searches on shared filter 40'), 'report: ' .. tostring(log_has(W1, 'last 5m')))

   local H0, hb = run_errands(ACE_HEAD_DIR, false)
   local H1, ha = run_errands(ACE_HEAD_DIR, true)
   check(H0.engine_caches == H1.engine_caches and H1.engine_caches <= 2, 'HEAD (already fixed): same engine caches with and without the mod (' .. H0.engine_caches .. ', ' .. H1.engine_caches .. ')')
   check(hb == ha, 'HEAD: same items with and without the mod')
   H1.intervals[1]()
   check(log_has(H1, 'restock searches on shared filter 0'), 'HEAD: nothing unwrapped')
end
MAX_EXTRA = nil

print('== 2c. a NearbyItemSearch from elsewhere is not touched')
do
   local W = new_world()
   load_ace(W, ACE_DIR)
   start_mod(W)
   local NIS = W.modules['stonehearth.services.server.inventory.nearby_item_search']
   local f = function() return true end
   local s = NIS('player_1', make_item(1, { location = {} }), f, f, {}, 1, function() end)
   check(s._filter_fn == f and s._spatial_cache_fix_full_filter == nil, 'filter unchanged, no extra check')
end

---------------------------------------------------------------------------------
print('== 3. RestockDirector key and destroy (radiant.class semantics)')
do
   local function make_director_class()
      local RestockDirector = radiant.class()
      function RestockDirector:__init(inventory, allow_stored)
         self._player_id = inventory.player_id
         self._director_name = allow_stored and 'INPUT_BIN' or 'RESTOCK'
         self._is_restockable_predicate_key = tostring(self)  -- as in ACE a14d0943 line 59
         self._is_restockable_predicate = stonehearth.ai:filter_from_key('restock_director', self._is_restockable_predicate_key,
               function(item) return inventory and allow_stored ~= nil end)
         self._storages_by_filter = { k = { fullness_listeners = {} } }
         for i = 1, 3 do
            self._storages_by_filter.k.fullness_listeners[i] = { destroy = function() inventory.destroyed = inventory.destroyed + 1 end }
         end
         stonehearth.ai:create_spatial_cache(self._is_restockable_predicate, self._is_restockable_predicate_key, 'restock_director')
      end
      function RestockDirector:destroy() end
      function RestockDirector:_get_next_restockable_item() end
      return RestockDirector
   end

   local function reboots(patched)
      local W = new_world()
      local RD = make_director_class()
      load_ace(W, ACE_DIR, RD)
      if patched then start_mod(W) end
      local inv = { player_id = 'player_1', destroyed = 0 }
      local d = RD(inv, false)
      local d2 = RD(inv, true)
      for _ = 1, 10 do   -- ACE watchdog: director:destroy(); director = RestockDirector(...)
         d:destroy()
         d = RD(inv, false)
      end
      return W, d, d2, inv
   end

   local W0 = reboots(false)
   check(W0.engine_caches == 12, 'unpatched: 2 directors + 10 reboots -> ' .. W0.engine_caches .. ' engine caches')
   local W1, d, d2, inv = reboots(true)
   check(log_has(W1, 'restock director: patched'), 'mod log: ' .. tostring(log_has(W1, 'restock director')))
   check(W1.engine_caches == 2, 'patched: 2 directors + 10 reboots -> ' .. W1.engine_caches .. ' engine caches')
   check(d._is_restockable_predicate_key == 'player_1:RESTOCK' and d2._is_restockable_predicate_key == 'player_1:INPUT_BIN',
         'keys: ' .. d._is_restockable_predicate_key .. ', ' .. d2._is_restockable_predicate_key)
   check(inv.destroyed == 30, 'destroy() released fullness listeners: ' .. inv.destroyed .. ' of 30')
   check(next(d._storages_by_filter) ~= nil, 'live director keeps its storages')
   local plain = setmetatable({}, getmetatable(d))
   check(tostring(plain):find('^table: ') ~= nil, 'tostring of a half-built director falls back to the address: ' .. tostring(plain))
   W1.intervals[1]()
   check(log_has(W1, 'restock directors created 12, fullness listeners dropped 30'), 'report: ' .. tostring(log_has(W1, 'last 5m')))
end

print(string.format('\n%d checks, %d failed', checks, failures))
return failures
