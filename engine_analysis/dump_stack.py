"""Call stack of the crashing thread in a Windows minidump, without symbols.

Reads the exception record and the registers at the moment of the crash,
then scans the crashing thread's stack for return addresses into the target
module (default stonehearthd.dll). A value counts as a return address only if
the bytes just before it, read from the module file on disk, are a call
instruction. Each one is named with the function table exported by
ExportFunctions.java.

    python dump_stack.py <dump.dmp> --dll <path\\stonehearthd.dll> --functions <functions.tsv>
                         [--module stonehearthd.dll] [--max-frames 60] [--all-threads]

Needs: pip install minidump pefile
Output holds addresses, register values and function names only.
"""
import argparse
import bisect
import logging
import struct
import sys

import pefile
from minidump.minidumpfile import MinidumpFile

logging.disable(logging.CRITICAL)   # the parser logs PEB errors on partial dumps

# x64 CONTEXT register offsets
REGS = {'Rax': 0x78, 'Rcx': 0x80, 'Rdx': 0x88, 'Rbx': 0x90, 'Rsp': 0x98, 'Rbp': 0xA0, 'Rsi': 0xA8,
        'Rdi': 0xB0, 'R8': 0xB8, 'R9': 0xC0, 'R10': 0xC8, 'R11': 0xD0, 'R12': 0xD8, 'R13': 0xE0,
        'R14': 0xE8, 'R15': 0xF0, 'Rip': 0xF8}
EXCEPTION_STREAM = 6
CODES = {0xC0000005: 'ACCESS_VIOLATION', 0xC0000374: 'HEAP_CORRUPTION', 0xC0000409: 'STACK_BUFFER_OVERRUN',
         0xC00000FD: 'STACK_OVERFLOW', 0x80000003: 'BREAKPOINT', 0xE06D7363: 'C++ EXCEPTION'}


class Functions:
    def __init__(self, path):
        rows = []
        self.base = 0x180000000
        if path:
            for line in open(path, encoding='utf-8'):
                if line.startswith('# image_base'):
                    self.base = int(line.split('\t')[1], 16)
                    continue
                if line.startswith(('#', 'range_start')):
                    continue
                p = line.rstrip('\n').split('\t')
                if len(p) >= 4:
                    rows.append((int(p[0], 16), int(p[1], 16), int(p[2], 16), p[3]))
        rows.sort()
        self.starts = [r[0] for r in rows]
        self.rows = rows

    def name(self, rva):
        i = bisect.bisect_right(self.starts, rva) - 1
        if i >= 0 and rva <= self.rows[i][1]:
            return f'{self.rows[i][3]}@{self.base + self.rows[i][2]:x}+{rva - self.rows[i][2]:x}'
        return f'rva_{rva:x}'


def call_before(pe, rva):
    """Kind and target of the call instruction that ends right before rva, or (None, None)."""
    try:
        b = pe.get_data(rva - 7, 7)
    except Exception:
        return None, None
    if len(b) < 7:
        return None, None
    if b[2] == 0xE8:                                   # call rel32
        return 'call rel32', rva + struct.unpack('<i', b[3:7])[0]
    if b[1] == 0xFF and b[2] == 0x15:                   # call [rip+disp32]
        return 'call [rip+x]', None
    def modrm_call(op, modrm, extra):
        return op == 0xFF and (modrm & 0x38) == 0x10 and (modrm >> 6) == extra
    if modrm_call(b[5], b[6], 3):                      # call reg
        return 'call reg', None
    if modrm_call(b[4], b[5], 1) or modrm_call(b[3], b[4], 1):   # call [reg+disp8] (with SIB)
        return 'call [reg+d8]', None
    if modrm_call(b[1], b[2], 2) or modrm_call(b[0], b[1], 2):   # call [reg+disp32]
        return 'call [reg+d32]', None
    if modrm_call(b[5], b[6], 0) or modrm_call(b[4], b[5], 0):   # call [reg]
        return 'call [reg]', None
    return None, None


def read_context(path, rva, size):
    with open(path, 'rb') as f:
        f.seek(rva)
        raw = f.read(size)
    return {k: struct.unpack_from('<Q', raw, off)[0] for k, off in REGS.items() if off + 8 <= len(raw)}


def exception_info(mf, path):
    """(thread_id, code, address, params, context dict) from the exception stream, or None."""
    for d in mf.directories:
        stype = getattr(d, 'StreamType', None)
        stype = getattr(stype, 'value', stype)
        if stype != EXCEPTION_STREAM:
            continue
        loc = d.Location
        with open(path, 'rb') as f:
            f.seek(loc.Rva)
            raw = f.read(loc.DataSize)
        thread_id = struct.unpack_from('<I', raw, 0)[0]
        code, flags, rec, addr, nparams = struct.unpack_from('<IIQQI', raw, 8)
        params = list(struct.unpack_from('<15Q', raw, 8 + 32))[:nparams]
        ctx_size, ctx_rva = struct.unpack_from('<II', raw, 8 + 152)
        return thread_id, code, addr, params, read_context(path, ctx_rva, ctx_size)
    return None


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('dump')
    ap.add_argument('--dll', required=True, help='the module file on disk (same build as in the dump)')
    ap.add_argument('--functions', help='functions.tsv from ExportFunctions.java')
    ap.add_argument('--module', default='stonehearthd.dll')
    ap.add_argument('--max-frames', type=int, default=60)
    ap.add_argument('--all-threads', action='store_true', help='also scan every other thread')
    a = ap.parse_args(argv)

    mf = MinidumpFile.parse(a.dump)
    reader = mf.get_reader()
    fns = Functions(a.functions)
    pe = pefile.PE(a.dll, fast_load=True)

    mods = []
    for m in mf.modules.modules:
        mods.append((m.baseaddress, m.endaddress, m.name.split('\\')[-1].lower()))
    mods.sort()
    target = next((m for m in mods if m[2] == a.module.lower()), None)
    if not target:
        sys.exit(f'{a.module} is not loaded in this dump')
    tbase = target[0]

    def where(v):
        i = bisect.bisect_right([m[0] for m in mods], v) - 1
        if i >= 0 and v < mods[i][1]:
            base, _, name = mods[i]
            if name == a.module.lower():
                return fns.name(v - base)
            return f'{name}+{v - base:x}'
        return None

    print(f'dump: {a.dump}')
    print(f'{a.module} loaded at {tbase:x} (functions table base {fns.base:x})')
    exc = exception_info(mf, a.dump)
    threads = {t.ThreadId: t for t in mf.threads.threads}
    if exc:
        tid, code, addr, params, ctx = exc
        print(f'exception: {code:#010x} {CODES.get(code, "")} at {addr:x} = {where(addr)} in thread {tid}')
        if code == 0xC0000005 and len(params) >= 2:
            kind = {0: 'read', 1: 'write', 8: 'execute'}.get(params[0], str(params[0]))
            print(f'  access violation: {kind} of address {params[1]:#x}')
        print('registers at the crash:')
        for k in ('Rip', 'Rsp', 'Rcx', 'Rdx', 'R8', 'R9', 'Rax', 'Rbx', 'Rsi', 'Rdi', 'Rbp', 'R10', 'R11'):
            if k in ctx:
                w = where(ctx[k])
                print(f'  {k:4} {ctx[k]:#018x}' + (f'  {w}' if w else ''))
        order = [tid] + ([t for t in threads if t != tid] if a.all_threads else [])
    else:
        print('no exception stream in this dump; scanning all threads')
        tid, ctx = None, {}
        order = list(threads)

    for t_id in order:
        t = threads.get(t_id)
        if t is None:
            print(f'\nthread {t_id}: not in the thread list')
            continue
        stack_lo = t.Stack.StartOfMemoryRange
        stack_hi = stack_lo + t.Stack.MemoryLocation.DataSize
        rsp = ctx.get('Rsp') if t_id == tid else t.ContextObject.Rsp
        rip = ctx.get('Rip') if t_id == tid else t.ContextObject.Rip
        start = rsp if rsp and stack_lo <= rsp < stack_hi else stack_lo
        print(f'\nthread {t_id}: rip {rip:#x} {where(rip) or ""}  stack {start:#x}..{stack_hi:#x}')
        try:
            data = reader.read(start, stack_hi - start)
        except Exception as e:
            print(f'  stack not readable: {e}')
            continue
        frames = 0
        prev_target = None
        for off in range(0, len(data) - 7, 8):
            v = struct.unpack_from('<Q', data, off)[0]
            if not (tbase <= v < target[1]):
                continue
            kind, callee = call_before(pe, v - tbase)
            if not kind:
                continue
            frames += 1
            callee_s = f'  -> calls {fns.name(callee)}' if callee is not None else ''
            print(f'  #{frames:<3} [{start + off:#x}] ret {v:#x}  {fns.name(v - tbase)}  ({kind}){callee_s}')
            if frames >= a.max_frames:
                break
        if frames == 0:
            print('  no validated return addresses into the module')


if __name__ == '__main__':
    main()
