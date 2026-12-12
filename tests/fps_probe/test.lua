-- fps_probe on stubs, Lua 5.1, no debug library. Global: MOD_FILE.
debug = nil
local log, inits, loops, intervals = {}, {}, {}, {}
local clock = 0
_host = { get_realtime = function() return clock end }
radiant = {
   log = { write = function(_, _, fmt, ...) log[#log + 1] = string.format(fmt, ...) end },
   events = { listen = function(_, ev, fn) inits[#inits + 1] = fn end },
   on_game_loop = function(_, fn) loops[#loops + 1] = fn end,
   set_realtime_interval = function(_, _, fn) intervals[#intervals + 1] = fn end,
}
assert(loadfile(MOD_FILE))()
for _, f in ipairs(inits) do f() end

local function frame(ms) clock = clock + ms / 1000; loops[1]() end
frame(0)                                  -- first frame only sets the clock
for i = 1, 180 do frame(40) end           -- 180 frames at 40 ms
for i = 1, 18 do frame(60) end            -- 18 at 60 ms
frame(500)                                -- one hitch
intervals[1]()
intervals[1]()                            -- a period without frames
for _, l in ipairs(log) do print(l) end

local failed = 0
local function check(cond, msg) print((cond and 'ok:   ' or 'FAIL: ') .. msg); if not cond then failed = failed + 1 end end
local function find(t) for _, l in ipairs(log) do if l:find(t, 1, true) then return l end end end
check(find('started: report every 10s'), 'started')
check(find('10s: 199 frames, 19.9 fps; frame ms median 40, p95 60, worst 500'), 'fps and frame times')
check(find('10s: no frames'), 'empty period')
print(failed == 0 and 'PASS' or ('FAILED ' .. failed))
return failed
