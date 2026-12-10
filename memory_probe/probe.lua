-- Memory Probe: diagnostics only, changes no game state.
--
-- Every REPORT_MINUTES it writes one line to stonehearth.log:
--    [memory_probe] server t=12m lua=812.4MB frames=1180 slow=3 max_gap=640ms pauses=0
-- Every FULL_GC_MINUTES it forces a full Lua collection and logs how much it
-- freed and how long it took:
--    [memory_probe] server full_gc before=812.4MB after=455.1MB freed=357.3MB took=910ms
-- Every CENSUS_MINUTES it counts every live Lua object by class / function /
-- table path (see census.lua) and logs the biggest groups, the groups that grew
-- most since the first census, and the largest tables:
--    [memory_probe] server census #4 objects=2310044 tables=1650012 ... took=6300ms
--    [memory_probe] server census #4 top  1 n=120334 last+212 first+90120 obj stonehearth.components.foo
--    [memory_probe] server census #4 grow  1 first+90120 last+212 n=120334 obj stonehearth.components.foo
--    [memory_probe] server census #4 large  1 entries=48211 last+3011 {} _G.stonehearth.ai._cache
--
-- Reading it:
--    lua keeps rising, full_gc frees a lot   -> GC falling behind
--    lua keeps rising, full_gc frees little  -> Lua leak (objects still referenced)
--    lua flat while Task Manager rises       -> native (engine) memory, not Lua
--    max_gap / slow rising over the session  -> the lag, measured (gaps ending a pause are left out)
--    census "grow" lines                     -> which objects the Lua leak is made of
--
-- The census stops the game while it walks the heap (seconds in a big town)
-- and needs extra Lua memory for its bookkeeping (roughly 50-100 bytes per
-- live object). Its pause is not counted as a slow frame.

local REPORT_MINUTES  = 1
local FULL_GC_MINUTES = 0       -- 0 disables the forced collection
local SLOW_FRAME_MS   = 250     -- a gap between game loops longer than this counts as "slow"
local CENSUS_MINUTES  = 15      -- 0 disables the object census
local CENSUS_TOP      = 20      -- lines per section of a census report

local Census = require('memory_probe.census')

local Probe = {}

local function now_s()
   return _host:get_realtime()   -- seconds, same clock radiant/modules/timer.lua uses
end

local function lua_mb()
   return collectgarbage('count') / 1024
end

local function write(side, format, ...)
   radiant.log.write('memory_probe', 0, '[memory_probe] ' .. side .. ' ' .. format, ...)
end

-- Server only: a pause can stop the game loop, so the first gap after it is the
-- pause, not lag. Every pause and resume goes through GameSpeedService:set_game_speed.
local pausing = false

local function watch_pauses()
   local service = stonehearth and stonehearth.game_speed
   if not service then
      return false
   end
   local set_game_speed = service.set_game_speed
   service.set_game_speed = function(self, speed, user_set)
      if speed == 0 then
         pausing = true
      end
      return set_game_speed(self, speed, user_set)
   end
   return true
end

function Probe.start(side)
   local started = now_s()
   local last_loop = nil
   local frames, slow, max_gap, pauses = 0, 0, 0, 0
   local watching_pauses = side ~= 'server'

   -- Kept allocation-free: runs every game loop.
   radiant.on_game_loop('memory_probe frame gap', function()
         local t = now_s()
         if not watching_pauses then
            watching_pauses = watch_pauses()
         end
         if pausing and stonehearth.game_speed:get_game_speed() ~= 0 then
            -- first loop after the pause: drop the gap it ends
            pausing = false
            pauses = pauses + 1
            last_loop = nil
         end
         if last_loop and not pausing then
            local gap = t - last_loop
            frames = frames + 1
            if gap > max_gap then
               max_gap = gap
            end
            if gap * 1000 > SLOW_FRAME_MS then
               slow = slow + 1
            end
         end
         last_loop = t
      end)

   radiant.set_realtime_interval('memory_probe report', REPORT_MINUTES * 60 * 1000, function()
         local ok, err = pcall(function()
               write(side, 't=%dm lua=%.1fMB frames=%d slow=%d max_gap=%dms pauses=%d',
                     math.floor((now_s() - started) / 60), lua_mb(), frames, slow, math.floor(max_gap * 1000), pauses)
            end)
         if not ok then
            write(side, 'report failed: %s', tostring(err))
         end
         frames, slow, max_gap, pauses = 0, 0, 0, 0
      end)

   if FULL_GC_MINUTES > 0 then
      radiant.set_realtime_interval('memory_probe full gc', FULL_GC_MINUTES * 60 * 1000, function()
            local before = lua_mb()
            local t0 = now_s()
            collectgarbage('collect')
            local took = now_s() - t0
            local after = lua_mb()
            write(side, 'full_gc before=%.1fMB after=%.1fMB freed=%.1fMB took=%dms',
                  before, after, before - after, math.floor(took * 1000))
            -- don't let the forced collection's own pause count as lag
            last_loop = nil
         end)
   end

   if CENSUS_MINUTES > 0 then
      local kept = {}            -- [1] = first snapshot, [2] = previous one
      local index = 0
      radiant.set_realtime_interval('memory_probe census', CENSUS_MINUTES * 60 * 1000, function()
            index = index + 1
            local before = lua_mb()
            local ok, snap, err = pcall(Census.take, now_s, kept)
            if not ok or not snap then
               write(side, 'census #%d failed: %s', index, tostring(ok and err or snap))
            else
               local ok2, err2 = pcall(Census.report, function(line)
                     write(side, '%s', line)
                  end, index, snap, kept[2], kept[1], CENSUS_TOP)
               if not ok2 then
                  write(side, 'census #%d report failed: %s', index, tostring(err2))
               end
               write(side, 'census #%d t=%dm lua_before=%.1fMB lua_after=%.1fMB',
                     index, math.floor((now_s() - started) / 60), before, lua_mb())
               kept[1] = kept[1] or snap
               kept[2] = snap
            end
            -- don't let the census' own pause count as lag
            last_loop = nil
         end)
   end

   write(side, 'started: report every %dm, full gc every %dm, census every %dm, lua=%.1fMB',
         REPORT_MINUTES, FULL_GC_MINUTES, CENSUS_MINUTES, lua_mb())
end

return Probe
