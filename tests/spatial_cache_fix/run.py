import sys
from lupa import lua51

ace_dir, ace_head_dir, vanilla_dir, mod_file, test_file = sys.argv[1:6]
lua = lua51.LuaRuntime(unpack_returned_tuples=True)
g = lua.globals()
g.ACE_DIR = ace_dir
g.ACE_HEAD_DIR = ace_head_dir
g.VANILLA_DIR = vanilla_dir
g.MOD_FILE = mod_file
print(lua.eval('_VERSION'))
failures = lua.execute(open(test_file, encoding='utf-8').read())
sys.exit(1 if failures else 0)
