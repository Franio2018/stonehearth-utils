-- Load Switch: turns off single sources of simulation load for A/B tests.
--
-- Nothing is switched off unless user_settings.json says so:
--    "mods": {
--       "load_switch": {
--          "hydrology": false,              water bodies stop flowing / filling
--          "farm_sunlight": false,          farms stop re-checking sky visibility
--          "static_scenario_poll": false    exploring no longer reveals scenarios
--       }
--    }
-- Missing or true = the game runs normally. The switches are not saved into the
-- savegame: remove them (or set true) and the next launch is normal again.
--
-- Log, once the save has loaded:
--    [load_switch] active: hydrology=off farm_sunlight=on static_scenario_poll=on
--    [probe_metrics] switch hydrology=0 farm_sunlight=1 static_scenario_poll=1
--
-- Use it only on a backed-up save: with hydrology off, water stays as it is.

local SWITCHES = { 'hydrology', 'farm_sunlight', 'static_scenario_poll' }

load_switch = {}

local function write(format, ...)
   radiant.log.write('load_switch', 0, '[load_switch] ' .. format, ...)
end

local function enabled(name)
   local ok, value = pcall(function() return _host:get_config('mods.load_switch.' .. name) end)
   return not (ok and value == false)
end

local function noop() end

-- Each returns true once the switch is applied.
local apply = {
   hydrology = function()
      local service = stonehearth.hydrology
      if not service then
         return false
      end
      -- the calendar interval calls self:_on_tick(); an instance field wins
      service._on_tick = noop
      return true
   end,

   farm_sunlight = function()
      local FarmerField = require 'stonehearth.components.farmer_field.farmer_field_component'
      if not FarmerField or not FarmerField._check_sky_visibility then
         return false
      end
      -- class-wide, after ACE has mixed its version in
      FarmerField._check_sky_visibility = noop
      return true
   end,

   static_scenario_poll = function()
      local service = stonehearth.static_scenario
      if not service then
         return false
      end
      service._on_poll = noop
      return true
   end,
}

local function apply_switches()
   local states, metrics, failed = {}, { 'switch' }, {}
   for _, name in ipairs(SWITCHES) do
      local on = enabled(name)
      if not on then
         local ok, result = pcall(apply[name])
         if not ok or not result then
            table.insert(failed, name .. (ok and '' or (' (' .. tostring(result) .. ')')))
            on = true   -- it is still running
         end
      end
      table.insert(states, name .. '=' .. (on and 'on' or 'off'))
      table.insert(metrics, name .. '=' .. (on and '1' or '0'))
   end
   write('active: %s', table.concat(states, ' '))
   if #failed > 0 then
      write('could not switch off: %s', table.concat(failed, ', '))
   end
   radiant.log.write('load_switch', 0, '[probe_metrics] %s', table.concat(metrics, ' '))
end

radiant.events.listen(load_switch, 'radiant:init', function()
      -- services and the ACE mixins are in place once the save has loaded
      radiant.set_realtime_timer('load_switch apply', 30 * 1000, function()
            local ok, err = pcall(apply_switches)
            if not ok then
               write('failed: %s', tostring(err))
            end
         end)
   end)

return load_switch
