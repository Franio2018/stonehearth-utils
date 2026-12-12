"""Lua call stacks (source:line per frame) from a full Windows dump, without symbols.

For a thread stuck in Lua (e.g. the server main thread of a hung game), finds
lua_State structures among the thread's registers and stack values and walks
each one's CallInfo chain, printing for every frame the chunk name and the
current line (Lua functions) or the C function's module+offset / Ghidra name.

    python lua_stack.py <dump.dmp> [--thread TID] [--state 0xADDR]
                        [--functions functions.tsv] [--max-states 4] [--max-frames 80]

Needs a dump with the Lua heap in it (a full dump; a minidump only has stacks).
Struct offsets are Lua 5.1.5 x64 as built in the game's lua-5.1.5.dll
(checked against its lua_gettop / lua_getstack code): lua_State top 0x10,
base 0x18, l_G 0x20, ci 0x28, savedpc 0x30, stack_last 0x38, stack 0x40,
end_ci 0x48, base_ci 0x50, stacksize 0x58; CallInfo 40 bytes (func +8,
savedpc +24, tailcalls +36); TValue 16 bytes; Closure isC +10, f / p +32;
Proto code +24, lineinfo +40, source +64, sizelineinfo +84, linedefined +96;
TString len +16, chars +24; global_State mainthread +184. Also walks the main
thread of each Lua universe found (the coroutine's resumer chain lives there).
Output holds chunk names, line numbers, addresses and function names only.

Needs: pip install minidump
"""
import argparse
import bisect
import logging
import struct
import sys

from minidump.minidumpfile import MinidumpFile

logging.disable(logging.CRITICAL)

LUA_TTHREAD, LUA_TFUNCTION = 8, 6
REG_NAMES = ('Rax', 'Rbx', 'Rcx', 'Rdx', 'Rsi', 'Rdi', 'Rbp', 'R8', 'R9', 'R10', 'R11', 'R12', 'R13', 'R14', 'R15')
STACK_SCAN = 8 * 1024 * 1024
G_MAINTHREAD = 184   # global_State.mainthread, found empirically in the game's lua-5.1.5.dll (test dump)


class Mem:
    def __init__(self, reader):
        self.r = reader

    def read(self, addr, size):
        try:
            return self.r.read(addr, size)
        except Exception:
            return None

    def q(self, addr):
        b = self.read(addr, 8)
        return struct.unpack('<Q', b)[0] if b and len(b) == 8 else None

    def i(self, addr):
        b = self.read(addr, 4)
        return struct.unpack('<i', b)[0] if b and len(b) == 4 else None

    def b(self, addr):
        b = self.read(addr, 1)
        return b[0] if b else None

    def tstring(self, ts):
        n = self.q(ts + 16)
        if n is None or n > 4096:
            return None
        raw = self.read(ts + 24, n)
        return raw.decode('utf-8', 'replace') if raw is not None else None


class Names:
    """module+offset, or a Ghidra function name inside stonehearthd.dll"""
    def __init__(self, mf, functions):
        self.mods = sorted((m.baseaddress, m.endaddress, m.name.split('\\')[-1]) for m in mf.modules.modules)
        self.starts = [m[0] for m in self.mods]
        self.fns = []
        if functions:
            for line in open(functions, encoding='utf-8'):
                if line.startswith(('#', 'range_start')):
                    continue
                p = line.rstrip('\n').split('\t')
                if len(p) >= 4:
                    self.fns.append((int(p[0], 16) - 0x180000000, p[3]))
            self.fns.sort()
        self.fn_starts = [f[0] for f in self.fns]

    def __call__(self, va):
        i = bisect.bisect_right(self.starts, va) - 1
        if i < 0 or va >= self.mods[i][1]:
            return f'{va:#x}'
        base, _, name = self.mods[i]
        rva = va - base
        if name.lower() == 'stonehearthd.dll' and self.fns:
            j = bisect.bisect_right(self.fn_starts, rva) - 1
            if j >= 0:
                start, fname = self.fns[j]
                return f'{name}!{fname}+{rva - start:#x}'
        return f'{name}+{rva:#x}'


def looks_like_state(m, p):
    if p is None or p < 0x10000 or p & 7:
        return None
    raw = m.read(p, 0x60)
    if not raw or len(raw) < 0x60 or raw[8] != LUA_TTHREAD:
        return None
    top, base, l_g, ci, savedpc, stack_last, stack, end_ci, base_ci = struct.unpack_from('<9Q', raw, 0x10)
    stacksize = struct.unpack_from('<i', raw, 0x58)[0]
    if not (stack <= base <= top <= stack_last) or not (base_ci <= ci < end_ci):
        return None
    if (ci - base_ci) % 40 or (end_ci - base_ci) % 40 or not (0 < stacksize < 10_000_000) or not l_g:
        return None
    return dict(addr=p, top=top, base=base, l_g=l_g, ci=ci, savedpc=savedpc, base_ci=base_ci,
                status=raw[10], depth=(ci - base_ci) // 40)


def frame(m, names, st, ci, top):
    func = m.q(ci + 8)
    tt = m.i(func + 8) if func else None
    tail = m.i(ci + 36) or 0
    tail_s = f'  (+{tail} tail calls)' if tail > 0 else ''
    if tt != LUA_TFUNCTION:
        return f'?? (func slot type {tt})'
    cl = m.q(func)
    if cl is None:
        return '?? (closure not in dump)'
    if m.b(cl + 10):
        return f'[C] {names(m.q(cl + 32) or 0)}{tail_s}'
    p = m.q(cl + 32)
    if p is None:
        return '?? (proto not in dump)'
    src_ts = m.q(p + 64)
    src = (m.tstring(src_ts) if src_ts else None) or '?'
    code, lineinfo = m.q(p + 24), m.q(p + 40)
    nline, defined = m.i(p + 84) or 0, m.i(p + 96)
    savedpc = st['savedpc'] if top else m.q(ci + 24)
    line = '?'
    if code and savedpc and lineinfo:
        pc = (savedpc - code) // 4 - 1
        if 0 <= pc < nline:
            line = m.i(lineinfo + 4 * pc)
    return f'{src.lstrip("@")}:{line}  (function at line {defined}){tail_s}'


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('dump')
    ap.add_argument('--thread', type=int, help='thread id to search for lua_States (default: all)')
    ap.add_argument('--state', help='walk this lua_State address instead of searching')
    ap.add_argument('--functions', help='functions.tsv exported from Ghidra for stonehearthd.dll')
    ap.add_argument('--max-states', type=int, default=4)
    ap.add_argument('--max-frames', type=int, default=80)
    a = ap.parse_args(argv)

    mf = MinidumpFile.parse(a.dump)
    m = Mem(mf.get_reader())
    names = Names(mf, a.functions)
    print(f'dump: {a.dump}')

    states = []
    if a.state:
        st = looks_like_state(m, int(a.state, 16))
        if not st:
            sys.exit(f'{a.state} does not look like a lua_State in this dump')
        states.append(('given', st))
    else:
        seen = set()
        for t in mf.threads.threads:
            if a.thread and t.ThreadId != a.thread:
                continue
            ctx = t.ContextObject
            cands = [(f'thread {t.ThreadId} {r}', getattr(ctx, r, None)) for r in REG_NAMES]
            lo = t.Stack.StartOfMemoryRange
            hi = lo + t.Stack.MemoryLocation.DataSize
            start = ctx.Rsp if lo <= ctx.Rsp < hi else lo
            data = m.read(start, min(hi - start, STACK_SCAN)) or b''
            cands += [(f'thread {t.ThreadId} stack {start + off:#x}', struct.unpack_from('<Q', data, off)[0])
                      for off in range(0, len(data) - 7, 8)]
            for where, v in cands:
                if v in seen:
                    continue
                st = looks_like_state(m, v)
                if st:
                    seen.add(v)
                    states.append((where, st))
        if not states:
            sys.exit('no lua_State found (is this a full dump? right thread?)')
    for _, st in list(states):
        main_l = m.q(st['l_g'] + G_MAINTHREAD)
        if main_l and all(main_l != s2['addr'] for _, s2 in states):
            mst = looks_like_state(m, main_l)
            if mst and mst['l_g'] == st['l_g']:
                states.append((f'mainthread of global_State {st["l_g"]:#x}', mst))

    for where, st in states[:a.max_states]:
        print(f'\nlua_State {st["addr"]:#x} (found in {where}): status {st["status"]}, {st["depth"]} Lua/C frames, '
              f'global_State {st["l_g"]:#x}')
        ci, n = st['ci'], 0
        while ci > st['base_ci'] and n < a.max_frames:
            print(f'  #{n:<3} {frame(m, names, st, ci, ci == st["ci"])}')
            ci -= 40
            n += 1
        if ci > st['base_ci']:
            print(f'  ... {(ci - st["base_ci"]) // 40} more frames')
    if len(states) > a.max_states:
        print(f'\n({len(states) - a.max_states} more lua_States found; raise --max-states to see them)')


if __name__ == '__main__':
    main()
