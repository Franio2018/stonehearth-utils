-- Restock Watchdog Fix
--
-- ACE gives every inventory a restock director and a watchdog. Every 30 game
-- minutes the watchdog checks:
--    director:has_items_in_queue() and now - director:get_last_success_time() > 3h
-- and, if so, destroys the director and builds a new one. A new director
-- registers every storage again and rescans every item, which is a
-- server-side CPU spike.
--
-- That check also fires for directors nobody uses. A faction without haulers
-- (NPC inventories) or a director with nothing restockable never succeeds,
-- so it is rebuilt every 3 game hours forever. In a 59 min run at 4x the log
-- had 77 "Restock director stuck. Rebooting it..." lines.
--
-- ACE fixed this on GitHub on 2026-12-09 (commit 375d2ca1, not on the
-- Workshop yet). It counts idle time from the last time a worker asked the
-- director for an errand:
--    director:get_idle_time() = last_consider_time - last_success_time
-- so a director nobody asks is never "stuck". This mod brings that rule to the
-- Workshop build of 2026-12-08:
--  - take_errand_to_consider records the time a worker asked (as ACE now does);
--  - get_last_success_time, whose only caller is the watchdog, returns the
--    value that makes the old check compute the new idle time:
--       now - result == last_consider - last_success.
-- ACE builds that already have get_idle_time are left alone.

local REPORT_MINUTES = 5

restock_watchdog_fix = {}

local avoided, reboots_left = 0, 0
local avoided_by_player = {}

local function write(format, ...)
   radiant.log.write('restock_watchdog_fix', 0, '[restock_watchdog_fix] ' .. format, ...)
end

local function patch()
   local RestockDirector = radiant.mods.require('stonehearth.services.server.inventory.restock_director')
   if type(RestockDirector) ~= 'table' then
      return 'not patched: RestockDirector not found'
   end
   if RestockDirector.get_idle_time ~= nil then
      return 'not patched: this ACE already uses idle time (get_idle_time)'
   end
   if type(RestockDirector.take_errand_to_consider) ~= 'function'
         or type(RestockDirector.get_last_success_time) ~= 'function' then
      return 'not patched: take_errand_to_consider or get_last_success_time not found'
   end
   local max_idle = stonehearth.calendar:parse_duration('3h')   -- ACE's RESTOCK_DIRECTOR_MAX_IDLE_TIME

   local original_take = RestockDirector.take_errand_to_consider
   function RestockDirector:take_errand_to_consider(...)
      self._restock_watchdog_fix_last_consider = stonehearth.calendar:get_elapsed_time()
      return original_take(self, ...)
   end

   local original_get = RestockDirector.get_last_success_time
   function RestockDirector:get_last_success_time()
      local last_success = original_get(self)
      if type(last_success) ~= 'number' then
         return last_success
      end
      -- ACE initialises the consider time to the success time; directors made
      -- before this patch (at load) get the same until a worker asks.
      local last_consider = rawget(self, '_restock_watchdog_fix_last_consider') or last_success
      local now = stonehearth.calendar:get_elapsed_time()
      local idle = last_consider - last_success
      if now - last_success > max_idle then
         if idle > max_idle then
            reboots_left = reboots_left + 1
         else
            avoided = avoided + 1
            local player_id = tostring(rawget(self, '_player_id'))
            avoided_by_player[player_id] = (avoided_by_player[player_id] or 0) + 1
         end
      end
      return now - idle
   end
   return 'patched'
end

radiant.events.listen(restock_watchdog_fix, 'radiant:init', function()
      local ok, result = pcall(patch)
      write('restock watchdog: %s', ok and tostring(result) or ('not patched: ' .. tostring(result)))
      radiant.set_realtime_interval('restock_watchdog_fix report', REPORT_MINUTES * 60 * 1000, function()
            local parts = {}
            for player_id, n in pairs(avoided_by_player) do
               parts[#parts + 1] = player_id .. ' ' .. n
            end
            write('last %dm: reboots avoided %d (%s), reboots still due %d',
                  REPORT_MINUTES, avoided, table.concat(parts, ', '), reboots_left)
            avoided, reboots_left = 0, 0
            avoided_by_player = {}
         end)
   end)

return restock_watchdog_fix
