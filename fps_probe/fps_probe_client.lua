-- FPS Probe: diagnostics only, changes nothing. Client side.
--
-- Every REPORT_SECONDS it logs the client's frame rate and frame-time spread:
--    [fps_probe] 10s: 231 frames, 23.1 fps; frame ms median 41, p95 62, worst 118
-- Used to compare graphics settings switched live (radiant:set_config_options
-- with persistConfig = false) with a fixed camera: note when each setting was
-- applied and read the lines that follow.

local REPORT_SECONDS = 10
local MAX_FRAMES = 4096       -- frame times kept per period (more than 400 fps over 10 s are dropped)

fps_probe = {}

local function write(format, ...)
   radiant.log.write('fps_probe', 0, '[fps_probe] ' .. format, ...)
end

local function now_s()
   return _host:get_realtime()
end

radiant.events.listen(fps_probe, 'radiant:init', function()
      local gaps = {}
      for i = 1, MAX_FRAMES do
         gaps[i] = 0
      end
      local n, last = 0, nil

      -- allocation-free: runs every client frame
      radiant.on_game_loop('fps_probe frame', function()
            local t = now_s()
            if last and n < MAX_FRAMES then
               n = n + 1
               gaps[n] = t - last
            end
            last = t
         end)

      radiant.set_realtime_interval('fps_probe report', REPORT_SECONDS * 1000, function()
            local ok, err = pcall(function()
                  if n == 0 then
                     write('%ds: no frames', REPORT_SECONDS)
                     return
                  end
                  local sorted = {}
                  for i = 1, n do
                     sorted[i] = gaps[i]
                  end
                  table.sort(sorted)
                  local function at(q)
                     return sorted[math.max(1, math.min(n, math.ceil(q * n)))] * 1000
                  end
                  write('%ds: %d frames, %.1f fps; frame ms median %.0f, p95 %.0f, worst %.0f',
                        REPORT_SECONDS, n, n / REPORT_SECONDS, at(0.5), at(0.95), sorted[n] * 1000)
               end)
            if not ok then
               write('report failed: %s', tostring(err))
            end
            n = 0
         end)
      write('started: report every %ds', REPORT_SECONDS)
   end)

return fps_probe
