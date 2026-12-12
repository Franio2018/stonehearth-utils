"""Test for engine_analysis/lua_stack.py on a real dump of Lua running in the
game's lua-5.1.5.dll (made by make_dump.py; the dump is not kept).

    python test.py <lua-5.1.5.dll> <scratch dir>
"""
import os
import subprocess
import sys

here = os.path.dirname(os.path.abspath(__file__))
tool = os.path.join(here, '..', '..', 'engine_analysis', 'lua_stack.py')
dll, scratch = sys.argv[1], sys.argv[2]
dump = os.path.join(scratch, 'lua_stack_test.dmp')
out = subprocess.run([sys.executable, '-I', os.path.join(here, 'make_dump.py'), dll, dump],
                     capture_output=True, text=True, check=True).stdout.split()
tid = out[3]
res = subprocess.run([sys.executable, '-I', tool, dump, '--thread', tid], capture_output=True, text=True, check=True).stdout
print(res)
os.remove(dump)

expected = [
   'mods/test/test_hang.lua:2  (function at line 1)',     # inner, at dump_now()
   'mods/test/test_hang.lua:7  (function at line 6)',     # middle, at inner(x)
   'mods/test/test_hang.lua:13  (function at line 12)',   # the coroutine body, at middle(1)
   '[C] lua-5.1.5.dll+',                                  # coroutine.resume, on the main thread
   'mods/test/test_hang.lua:16  (function at line 11)',   # run, at coroutine.resume
   'mods/test/test_hang.lua:19  (function at line 0)',    # the chunk, at run()
]
failed = 0
pos = 0
for e in expected:
   i = res.find(e, pos)
   print(('ok:   ' if i >= 0 else 'FAIL: ') + e)
   if i < 0:
      failed += 1
   else:
      pos = i
print('PASS' if failed == 0 else f'FAILED {failed}')
sys.exit(failed)
