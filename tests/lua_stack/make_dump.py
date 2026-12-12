"""Test fixture for engine_analysis/lua_stack.py: runs Lua code in the game's
lua-5.1.5.dll (via ctypes) and, from a C function called deep inside a
coroutine, writes a full-memory dump of this process. Prints the coroutine's
lua_State address and the thread id for the checker.

    python make_dump.py <lua-5.1.5.dll> <out.dmp>
"""
import ctypes
import ctypes.wintypes as w
import msvcrt
import sys

dll_path, out_path = sys.argv[1], sys.argv[2]
lua = ctypes.CDLL(dll_path)
lua.luaL_newstate.restype = ctypes.c_void_p
lua.luaL_openlibs.argtypes = [ctypes.c_void_p]
lua.luaL_loadbuffer.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p]
lua.lua_pcall.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int]
lua.lua_pushcclosure.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int]
lua.lua_setfield.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p]
lua.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
lua.lua_tolstring.restype = ctypes.c_char_p

dbghelp = ctypes.WinDLL('dbghelp')
k32 = ctypes.WinDLL('kernel32')
k32.GetCurrentProcess.restype = w.HANDLE
dbghelp.MiniDumpWriteDump.argtypes = [w.HANDLE, w.DWORD, w.HANDLE, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
MINIDUMP_WITH_FULL_MEMORY = 2
seen = {}

LUA_CFUNC = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p)


@LUA_CFUNC
def dump_now(L):
    seen['state'] = L
    seen['thread'] = k32.GetCurrentThreadId()
    with open(out_path, 'wb') as f:
        ok = dbghelp.MiniDumpWriteDump(k32.GetCurrentProcess(), k32.GetCurrentProcessId(),
                                       msvcrt.get_osfhandle(f.fileno()), MINIDUMP_WITH_FULL_MEMORY, None, None, None)
    seen['ok'] = ok
    return 0


CODE = b"""local function inner(x)
   dump_now()
   return x + 1
end

local function middle(x)
   local y = inner(x)
   return y * 2
end

function run()
   local co = coroutine.create(function()
      local r = middle(1)
      return r
   end)
   assert(coroutine.resume(co))
end

run()
"""

L = lua.luaL_newstate()
lua.luaL_openlibs(L)
lua.lua_pushcclosure(L, ctypes.cast(dump_now, ctypes.c_void_p), 0)
lua.lua_setfield(L, -10002, b'dump_now')
assert lua.luaL_loadbuffer(L, CODE, len(CODE), b'@mods/test/test_hang.lua') == 0
rc = lua.lua_pcall(L, 0, 0, 0)
if rc != 0:
    sys.exit('lua error: ' + lua.lua_tolstring(L, -1, None).decode())
print(f'state {seen["state"]:#x} thread {seen["thread"]} dump_ok {seen["ok"]}')
