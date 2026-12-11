-- Test for restock_watchdog_fix against the real ACE restock_director.lua.
-- Globals: ACE_DIR (Workshop build 2026-12-08 == GitHub a14d0943), ACE_HEAD_DIR, MOD_FILE.
-- The watchdog condition is copied verbatim from ACE a14d0943 monkey_patches/ace_inventory.lua.

local failures, checks = 0, 0
local function check(cond, msg)
   checks = checks + 1
   if not cond then failures = failures + 1 print('FAIL: ' .. msg) else print('ok:   ' .. msg) end
end

debug = nil   -- the game's sandbox

local HOUR = 3600
local function new_world()
   local W = { log = {}, init = {}, intervals = {}, now = 0 }
   local RADIANT_CLASS_MT = {}
   function RADIANT_CLASS_MT:__call(...)
      local obj = setmetatable({}, self)
      if obj.__init then obj:__init(...) end
      return obj
   end
   local P
   P = setmetatable({}, { __index = function() return P end, __call = function() return P end })
   _radiant = { csg = { Point3 = P }, sim = { topology = { are_connected = function() return true end } } }
   stonehearth = {
      calendar = {
         get_elapsed_time = function() return W.now end,
         parse_duration = function(_, s) assert(s == '3h') return 3 * HOUR end,
      },
      constants = { item_quality = { NORMAL = 1 } },
   }
   radiant = {
      class = function() local c = {} c.__index = c c.__class = c return setmetatable(c, RADIANT_CLASS_MT) end,
      log = {
         write = function(_, _, fmt, ...) W.log[#W.log + 1] = string.format(fmt, ...) end,
         create_logger = function() return setmetatable({}, { __index = function() return function() end end }) end,
      },
      events = { listen = function(_, ev, fn) if ev == 'radiant:init' then W.init[#W.init + 1] = fn end end },
      set_realtime_interval = function(_, _, fn) W.intervals[#W.intervals + 1] = fn end,
      entities = setmetatable({}, { __index = function() return function() end end }),
      terrain = { is_supported = function() return true end },
      gamestate = { now = function() return 0 end },
      mods = { require = function(path) return assert(W.modules[path], path) end },
   }
   local constants = { inventory = { MAX_SIGNIFICANT_PATH_LENGTH = 10, restock_director = setmetatable({}, { __index = function() return 1 end }) },
                       ai = { RESERVATION_LEASE_NAME = 'lease' } }
   require = function(path)
      if path == 'stonehearth.constants' then return constants end
      return radiant.class()   -- Material, NearbyItemSearch: not used here
   end
   W.modules = {}
   return W
end

local function load_director(W, dir)
   local RD = assert(loadfile(dir .. '/restock_director.lua'))()
   RD.take_errand_to_consider = function() return nil end   -- the real one needs a whole town
   W.modules['stonehearth.services.server.inventory.restock_director'] = RD
   return RD
end

local function start_mod(W)
   assert(loadfile(MOD_FILE))()
   for _, fn in ipairs(W.init) do fn() end
end

local function log_has(W, text)
   for _, line in ipairs(W.log) do if line:find(text, 1, true) then return line end end
end

-- a director as the real __init leaves the parts the watchdog reads
local function director(RD, W, player_id)
   return setmetatable({
      _player_id = player_id,
      _last_success_time = W.now,
      _restockable_high_quality_items_queue = { get_size = function() return 0 end },
      _restockable_items_queue = { get_size = function() return 5 end },   -- items waiting
      _reconsidering_items = {}, _failed_items = {},
   }, RD)
end

-- ACE a14d0943 ace_inventory.lua line 181, verbatim condition
local RESTOCK_DIRECTOR_MAX_IDLE_TIME = 3 * HOUR
local function watchdog_says_stuck(director)
   return director:has_items_in_queue() and stonehearth.calendar:get_elapsed_time() - director:get_last_success_time() > RESTOCK_DIRECTOR_MAX_IDLE_TIME
end

-- run 12 game hours, watchdog every 30 min; worker asks every `ask` s (nil = never),
-- a restock succeeds every `succeed` s (nil = never). Returns reboots.
local function run(patched, ask, succeed)
   local W = new_world()
   local RD = load_director(W, ACE_DIR)
   if patched then start_mod(W) end
   local d = director(RD, W, 'player_1')
   local reboots = 0
   for t = 60, 12 * HOUR, 60 do
      W.now = t
      if ask and t % ask == 0 then d:take_errand_to_consider() end
      if succeed and t % succeed == 0 then d._last_success_time = t end
      if t % 1800 == 0 and watchdog_says_stuck(d) then
         reboots = reboots + 1
         d = director(RD, W, 'player_1')   -- director = RestockDirector(...)
      end
   end
   return reboots, W
end

print('== scenarios, 12 game hours')
local cases = {
   { 'nobody asks (NPC faction / unused director)', nil, nil, 3, 0 },
   { 'workers ask every 10 min, nothing ever restocked', 600, nil, 3, 3 },
   { 'workers ask every 10 min, a restock every hour', 600, HOUR, 0, 0 },
   { 'workers asked only in the first hour', 'first_hour', nil, 3, 0 },
}
for _, c in ipairs(cases) do
   local name, ask, succeed, want_old, want_new = c[1], c[2], c[3], c[4], c[5]
   local old_r, new_r
   if ask == 'first_hour' then
      -- custom: asks during the first hour only
      local function custom(patched)
         local W = new_world(); local RD = load_director(W, ACE_DIR)
         if patched then start_mod(W) end
         local d = director(RD, W, 'player_1'); local reboots = 0
         for t = 60, 12 * HOUR, 60 do
            W.now = t
            if t <= HOUR and t % 600 == 0 then d:take_errand_to_consider() end
            if t % 1800 == 0 and watchdog_says_stuck(d) then reboots = reboots + 1; d = director(RD, W, 'player_1') end
         end
         return reboots
      end
      old_r, new_r = custom(false), custom(true)
   else
      old_r = run(false, ask, succeed)
      new_r = run(true, ask, succeed)
   end
   check(old_r == want_old and new_r == want_new,
         string.format('%s: reboots without mod %d (want %d), with mod %d (want %d)', name, old_r, want_old, new_r, want_new))
end

print('== mod log and report')
do
   local _, W = run(true, nil, nil)
   check(log_has(W, 'restock watchdog: patched'), tostring(log_has(W, 'restock watchdog')))
   W.intervals[1]()
   check(log_has(W, 'reboots avoided 18 (player_1 18), reboots still due 0'), 'report: ' .. tostring(log_has(W, 'last 5m')))
end

print('== ACE HEAD (already has get_idle_time) is left alone')
do
   local W = new_world()
   local RD = load_director(W, ACE_HEAD_DIR)
   local before = RD.get_last_success_time
   start_mod(W)
   check(log_has(W, 'not patched: this ACE already uses idle time'), tostring(log_has(W, 'restock watchdog')))
   check(RD.get_last_success_time == before, 'get_last_success_time untouched')
end

print(string.format('\n%d checks, %d failed', checks, failures))
return failures
