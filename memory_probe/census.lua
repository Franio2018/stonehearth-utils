-- Lua object census: walks everything reachable from the registry and _G
-- and counts live objects by what they are. Diagnostics only, changes nothing.
--
-- Groups (the label after n=... in the log):
--    obj <class>          instance of a class; the class is named after its
--                         module (package.loaded), its __classname, or the file
--                         its methods are defined in ("class@path/file.lua")
--    {} <path>            plain table, named by the first path it was reached
--                         through, e.g. "{} _G.stonehearth.ai._registry[n]"
--    fn <file>:<line>     closures created from the function defined there
--    thread @<file>:<line> <status>   coroutines, by their outermost Lua frame
--    ud <tostring>        userdata (engine objects), digits replaced by #
--
-- Plain-table paths come from a depth-first walk, so the same table can get a
-- different path from one census to the next. Class, function and thread
-- groups are stable; trust their deltas first.
--
-- Weak references are not followed: an object only reachable through a weak
-- table is about to be collected and is not counted.

local Census = {}

local dbg = debug
local getinfo     = dbg and dbg.getinfo
local getlocal    = dbg and dbg.getlocal
local getupvalue  = dbg and dbg.getupvalue
local getregistry = dbg and dbg.getregistry
local raw_getmetatable = (dbg and dbg.getmetatable) or getmetatable
local getfenv_any = (dbg and dbg.getfenv) or getfenv

local type, next, rawget, pcall, tostring = type, next, rawget, pcall, tostring
local format, sort = string.format, table.sort

local MAX_LABEL    = 100    -- plain-table paths stop growing past this length
local LARGE_TABLE  = 1000   -- tables with at least this many entries are reported by size
local MAX_THREAD_LEVELS = 200

local function short_src(info)
   local s = info.short_src or info.source or '?'
   s = s:gsub('\\', '/'):gsub('^.*/mods/', '')
   return s
end

local function fn_label(f)
   local info = getinfo(f, 'S')
   if not info or info.what == 'C' then
      return 'fn [C]'
   end
   return 'fn ' .. short_src(info) .. ':' .. (info.linedefined or 0)
end

local function extend(base, key)
   if key == nil or #base >= MAX_LABEL then
      return base
   end
   local kt = type(key)
   if kt == 'string' then
      if #key <= 40 and key:find('^[%a_][%w_]*$') then
         return base .. '.' .. key
      end
      return base .. '[str]'
   elseif kt == 'number' then
      return base .. '[n]'
   end
   return base .. '[' .. kt .. ']'
end

local function build_module_names()
   local names = {}
   local loaded = package and package.loaded
   if loaded then
      for name, mod in next, loaded do
         if type(mod) == 'table' and names[mod] == nil then
            names[mod] = name
         end
      end
   end
   return names
end

local function class_name_field(c)
   if type(c) ~= 'table' then
      return nil
   end
   local n = rawget(c, '__classname') or rawget(c, '__name')
   return type(n) == 'string' and n or nil
end

local function methods_file(c)
   if type(c) ~= 'table' then
      return nil
   end
   local k, v = next(c)
   local tries = 0
   while k ~= nil and tries < 64 do
      if type(v) == 'function' then
         local info = getinfo(v, 'S')
         if info and info.what ~= 'C' then
            return 'class@' .. short_src(info)
         end
      end
      k, v = next(c, k)
      tries = tries + 1
   end
   return nil
end

-- Returns the group label of an instance ("obj <class>") and the base for
-- the paths of plain tables it holds ("{} <class>").
local function class_label(mt, names, cache)
   local label = cache[mt]
   if label then
      return label, cache[label]
   end
   local idx = rawget(mt, '__index')
   if type(idx) ~= 'table' then
      idx = nil
   end
   local name = names[mt] or (idx and names[idx])
                or class_name_field(mt) or class_name_field(idx)
                or methods_file(idx) or methods_file(mt)
                or 'table with metatable'
   label = 'obj ' .. name
   cache[mt] = label
   cache[label] = '{} ' .. name
   return label, cache[label]
end

local function userdata_label(u)
   local ok, s = pcall(tostring, u)
   if not ok or type(s) ~= 'string' then
      return 'ud ?'
   end
   s = s:gsub('0x%x+', ''):gsub('%x%x%x%x%x%x%x%x+', ''):gsub('%d+', '#'):gsub('%s+', ' ')
   if #s > 60 then
      s = s:sub(1, 60)
   end
   return 'ud ' .. s
end

local function weak_mode(mt)
   local mode = mt and rawget(mt, '__mode')
   if type(mode) ~= 'string' then
      return false, false
   end
   return mode:find('k', 1, true) ~= nil, mode:find('v', 1, true) ~= nil
end

-- Returns a snapshot:
--    { objects, tables, functions, threads, userdata, took,
--      groups = { [label] = count }, large = { [label] = biggest size } }
-- or nil, error. Snapshots listed in `ignore` (earlier results kept by the
-- caller) are skipped so they don't show up in their own census.
function Census.take(clock, ignore)
   if not (getinfo and getlocal and getupvalue and getregistry) then
      return nil, 'debug library not available'
   end
   local t0 = clock()

   local names = build_module_names()
   local class_cache = {}
   local seen = {}
   local groups = {}
   local large = {}
   local stack_obj, stack_hint, sp = {}, {}, 0
   local n_table, n_fn, n_thread, n_ud = 0, 0, 0, 0

   -- the census' own bookkeeping is not part of the game
   for _, own in next, { seen, groups, large, names, class_cache, stack_obj, stack_hint } do
      seen[own] = true
   end
   if ignore then
      seen[ignore] = true
      for _, snap in next, ignore do
         seen[snap] = true
         if type(snap) == 'table' then
            if snap.groups then seen[snap.groups] = true end
            if snap.large then seen[snap.large] = true end
         end
      end
   end

   local function push(o, base, key)
      local t = type(o)
      if (t == 'table' or t == 'function' or t == 'thread' or t == 'userdata') and not seen[o] then
         seen[o] = true
         sp = sp + 1
         stack_obj[sp] = o
         stack_hint[sp] = extend(base, key)
      end
   end
   seen[push] = true

   push(_G, '{} _G')
   push(getregistry(), '{} registry')

   while sp > 0 do
      local o, hint = stack_obj[sp], stack_hint[sp]
      stack_obj[sp], stack_hint[sp] = nil, nil
      sp = sp - 1
      local t = type(o)

      if t == 'table' then
         n_table = n_table + 1
         local mt = raw_getmetatable(o)
         local label, base = hint, hint
         if names[o] then
            label = '{} ' .. names[o]
            base = label
         elseif mt then
            label, base = class_label(mt, names, class_cache)
         end
         groups[label] = (groups[label] or 0) + 1
         if mt then
            push(mt, base, '__mt')
         end
         local weak_k, weak_v = weak_mode(mt)
         local size = 0
         for k, v in next, o do
            size = size + 1
            if not weak_k then
               push(k, base, '__key')
            end
            if not weak_v then
               push(v, base, k)
            end
         end
         if size >= LARGE_TABLE and (large[label] or 0) < size then
            large[label] = size
         end

      elseif t == 'function' then
         n_fn = n_fn + 1
         local label = fn_label(o)
         groups[label] = (groups[label] or 0) + 1
         local i = 1
         while true do
            local name, v = getupvalue(o, i)
            if name == nil then
               break
            end
            push(v, label, name)
            i = i + 1
         end
         if getfenv_any then
            local ok, env = pcall(getfenv_any, o)
            if ok then
               push(env, label, '__env')
            end
         end

      elseif t == 'thread' then
         n_thread = n_thread + 1
         local where
         local lvl = 0
         while lvl < MAX_THREAD_LEVELS do
            local info = getinfo(o, lvl, 'Sf')
            if not info then
               break
            end
            if info.what ~= 'C' then
               -- keep overwriting: the last Lua frame is the coroutine's body
               where = short_src(info) .. ':' .. (info.linedefined or 0)
            end
            push(info.func, '{} thread', nil)
            local i = 1
            while true do
               local name, v = getlocal(o, lvl, i)
               if name == nil then
                  break
               end
               push(v, '{} thread local', name)
               i = i + 1
            end
            lvl = lvl + 1
         end
         local label = 'thread @' .. (where or '?') .. ' ' .. coroutine.status(o)
         groups[label] = (groups[label] or 0) + 1
         if getfenv_any then
            local ok, env = pcall(getfenv_any, o)
            if ok then
               push(env, label, '__env')
            end
         end

      else -- userdata
         n_ud = n_ud + 1
         local label = userdata_label(o)
         groups[label] = (groups[label] or 0) + 1
         local mt = raw_getmetatable(o)
         if mt then
            push(mt, label, '__mt')
         end
         if getfenv_any then
            local ok, env = pcall(getfenv_any, o)
            if ok then
               push(env, label, '__env')
            end
         end
      end
   end

   return {
      objects = n_table + n_fn + n_thread + n_ud,
      tables = n_table, functions = n_fn, threads = n_thread, userdata = n_ud,
      groups = groups, large = large,
      took = clock() - t0,
   }
end

local function sorted_keys(map, score)
   local keys = {}
   for k in next, map do
      keys[#keys + 1] = k
   end
   sort(keys, function(a, b)
         local sa, sb = score(a), score(b)
         if sa ~= sb then
            return sa > sb
         end
         return a < b
      end)
   return keys
end

-- Writes the snapshot as log lines through write(line). prev and first are
-- earlier snapshots (or nil) for the deltas.
function Census.report(write, index, snap, prev, first, top)
   local pg = prev and prev.groups or {}
   local fg = first and first.groups or {}

   write(format('census #%d objects=%d tables=%d functions=%d threads=%d userdata=%d groups=%d took=%dms',
         index, snap.objects, snap.tables, snap.functions, snap.threads, snap.userdata,
         (function() local n = 0 for _ in next, snap.groups do n = n + 1 end return n end)(),
         math.floor(snap.took * 1000)))

   local g = snap.groups
   local biggest = sorted_keys(g, function(k) return g[k] end)
   for i = 1, math.min(top, #biggest) do
      local k = biggest[i]
      write(format('census #%d top %2d n=%d last%+d first%+d %s',
            index, i, g[k], g[k] - (pg[k] or 0), g[k] - (fg[k] or 0), k))
   end

   if first and first ~= snap then
      -- groups that existed only in the first census count as negative growth
      local all = {}
      for k in next, g do all[k] = true end
      local growth = function(k) return (g[k] or 0) - (fg[k] or 0) end
      local growing = sorted_keys(all, growth)
      local shown = 0
      for i = 1, #growing do
         local k = growing[i]
         local d = growth(k)
         if d <= 0 or shown >= top then
            break
         end
         shown = shown + 1
         write(format('census #%d grow %2d first%+d last%+d n=%d %s',
               index, shown, d, g[k] - (pg[k] or 0), g[k], k))
      end
      if shown == 0 then
         write(format('census #%d grow none since the first census', index))
      end
   end

   local l = snap.large
   local pl = prev and prev.large or {}
   local largest = sorted_keys(l, function(k) return l[k] end)
   for i = 1, math.min(top, #largest) do
      local k = largest[i]
      write(format('census #%d large %2d entries=%d last%+d %s',
            index, i, l[k], l[k] - (pl[k] or 0), k))
   end
end

return Census
