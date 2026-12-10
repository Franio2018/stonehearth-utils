-- Receives the UI's periodic measurements (ui/leak_probe.js) and writes them to
-- stonehearth.log, where the analysis script picks them up.
local LeakProbeCallHandler = class()

local MAX_LINE = 8000

function LeakProbeCallHandler:log_ui(session, response, lines)
   if type(lines) ~= 'table' then
      lines = { lines }
   end
   for _, line in ipairs(lines) do
      line = tostring(line):gsub('[\r\n]', ' ')
      if #line > MAX_LINE then
         line = line:sub(1, MAX_LINE)
      end
      radiant.log.write('leak_probe', 0, '%s', line)
   end
   response:resolve({})
end

return LeakProbeCallHandler
