-- Sim Speed Fix: small server-side cuts of simulation work that changes
-- nothing a player would notice. Each patch checks the code it replaces and
-- logs what it did every REPORT_MINUTES.
--
-- 1. Farm sunlight (ACE). Every farm field checks its sky visibility every
--    3 game hours (SUNLIGHT_CHECK_FREQUENCY): one upward ray per plot along
--    the field's centre line, about 20 ms per field. In a 30-citizen town at
--    4x that was ~470 checks and 4-9 s of simulation time per 5 minutes, each
--    one a 20 ms hitch. A field's sky only changes when something is built
--    above it, so this lets each field check at most once per game day. The
--    first check after load always runs.

local REPORT_MINUTES = 5
local SKY_CHECK_INTERVAL = '1d'

sim_speed_fix = {}

local stats = { sky_checked = 0, sky_skipped = 0 }

local function write(format, ...)
   radiant.log.write('sim_speed_fix', 0, '[sim_speed_fix] ' .. format, ...)
end

local farm_patched = false

local function patch_farm_sunlight()
   if farm_patched then
      return nil   -- already done
   end
   local FarmerField = radiant.mods.require('stonehearth.components.farmer_field.farmer_field_component')
   if type(FarmerField) ~= 'table' or type(FarmerField._check_sky_visibility) ~= 'function' then
      return 'not patched yet: no _check_sky_visibility (ACE not loaded, or not monkey-patched yet)'
   end
   farm_patched = true
   local original = FarmerField._check_sky_visibility
   local interval = stonehearth.calendar:parse_duration(SKY_CHECK_INTERVAL)
   if type(interval) ~= 'number' or interval <= 0 then
      return 'not patched: cannot parse ' .. SKY_CHECK_INTERVAL
   end

   function FarmerField:_check_sky_visibility(...)
      local now = stonehearth.calendar:get_elapsed_time()
      local last = rawget(self, '_sim_speed_fix_sky_checked')
      if last and now - last < interval and self._sky_visibility ~= nil then
         stats.sky_skipped = stats.sky_skipped + 1
         return
      end
      self._sim_speed_fix_sky_checked = now
      stats.sky_checked = stats.sky_checked + 1
      return original(self, ...)
   end
   return 'patched (at most once per ' .. SKY_CHECK_INTERVAL .. ' per field)'
end

local function run_patch(name, fn)
   local ok, result = pcall(fn)
   if not ok then
      result = 'not patched: ' .. tostring(result)
   end
   if result ~= nil then
      write('%s: %s', name, tostring(result))
   end
end

-- ACE mixes its farmer field methods in when it gets radiant:required_loaded,
-- which in game comes after this mod's radiant:init (the first version
-- patched at radiant:init and found no _check_sky_visibility). ACE announces
-- the end of its monkey patching with this event; patch then, and also try at
-- radiant:init in case the order is the other way round. Patches apply once.
radiant.events.listen(radiant, 'stonehearth_ace:server:required_loaded', function()
      run_patch('farm sunlight', patch_farm_sunlight)
   end)

radiant.events.listen(sim_speed_fix, 'radiant:init', function()
      run_patch('farm sunlight', patch_farm_sunlight)
      radiant.set_realtime_timer('sim_speed_fix late patch', 30 * 1000, function()
            run_patch('farm sunlight', patch_farm_sunlight)
         end)
      radiant.set_realtime_interval('sim_speed_fix report', REPORT_MINUTES * 60 * 1000, function()
            write('last %dm: farm sky checks run %d, skipped %d', REPORT_MINUTES, stats.sky_checked, stats.sky_skipped)
            stats.sky_checked, stats.sky_skipped = 0, 0
         end)
   end)

return sim_speed_fix
