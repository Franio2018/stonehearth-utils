// Decompiles functions given by address or (partial) name, optionally with
// their callers and callees up to a depth.
//
// Headless args: <out_dir> <depth> <address|range|name> [...]
//   e.g.  Decompile.java C:/Users/Franek/re/out/fn 1 140a3b2c0 Topology::Update
//         Decompile.java C:/Users/Franek/re/out/fn 0 180b00000-180b32000
// depth 0 = only the given functions, 1 = also direct callers and callees.
// A name matches every function whose full name contains it, and every
// virtual method of each RTTI class whose name contains it.
// @category Stonehearth

import ghidra.app.decompiler.DecompInterface;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.FunctionIterator;
import ghidra.program.model.symbol.Symbol;
import ghidra.program.model.symbol.SymbolIterator;

import java.io.File;
import java.io.PrintWriter;
import java.util.*;

public class Decompile extends GhidraScript {

    @Override
    protected void run() throws Exception {
        String[] args = getScriptArgs();
        if (args.length < 3) {
            printerr("usage: Decompile.java <out_dir> <depth> <address|name> ...");
            return;
        }
        File out = new File(args[0]);
        out.mkdirs();
        int depth = Integer.parseInt(args[1]);

        Set<Function> start = new LinkedHashSet<>();
        for (int i = 2; i < args.length; i++) {
            String q = args[i];
            // an address range "start-end": every function whose entry lies in it
            if (q.matches("(?i)(0x)?[0-9a-f]+-(0x)?[0-9a-f]+")) {
                String[] ab = q.split("-");
                Address lo = toAddr(ab[0]);
                Address hi = toAddr(ab[1]);
                int n = 0;
                for (Function g : currentProgram.getFunctionManager().getFunctions(lo, true)) {
                    if (g.getEntryPoint().compareTo(hi) > 0) {
                        break;
                    }
                    start.add(g);
                    n++;
                }
                println("range " + q + ": " + n + " functions");
                continue;
            }
            Function f = null;
            try {
                Address a = toAddr(q);
                f = a == null ? null : getFunctionContaining(a);
            } catch (Exception e) {
                // not an address
            }
            if (f != null) {
                start.add(f);
                continue;
            }
            FunctionIterator fi = currentProgram.getFunctionManager().getFunctions(true);
            int n = 0;
            while (fi.hasNext()) {
                Function g = fi.next();
                if (g.getName(true).contains(q)) {
                    start.add(g);
                    n++;
                }
            }
            // a class name: every virtual method in its vftable(s)
            SymbolIterator vts = currentProgram.getSymbolTable().getSymbols("vftable");
            while (vts.hasNext()) {
                Symbol vt = vts.next();
                if (!vt.getParentNamespace().getName(true).contains(q)) {
                    continue;
                }
                int ptr = currentProgram.getDefaultPointerSize();
                for (int slotIdx = 0; slotIdx < 256; slotIdx++) {
                    Address slot = vt.getAddress().add((long) slotIdx * ptr);
                    if (slotIdx > 0 && getSymbolAt(slot) != null) {
                        break; // next vftable
                    }
                    Function g;
                    try {
                        long v = ptr == 8 ? getLong(slot) : (getInt(slot) & 0xffffffffL);
                        g = getFunctionAt(toAddr(v));
                    } catch (Exception e) {
                        break;
                    }
                    if (g == null) {
                        break;
                    }
                    start.add(g);
                    n++;
                }
            }
            if (n == 0) {
                printerr("no function or class for '" + q + "'");
            }
        }

        // MSVC incremental linking puts jump thunks in vftables and call sites:
        // work on the real functions behind them.
        Set<Function> resolved = new LinkedHashSet<>();
        for (Function f : start) {
            resolved.add(real(f));
        }
        start = resolved;

        Set<Function> all = new LinkedHashSet<>(start);
        Set<Function> frontier = new LinkedHashSet<>(start);
        for (int d = 0; d < depth; d++) {
            Set<Function> next = new LinkedHashSet<>();
            for (Function f : frontier) {
                for (Function c : callers(f)) {
                    next.add(c);
                }
                for (Function c : f.getCalledFunctions(monitor)) {
                    next.add(real(c));
                }
            }
            next.removeAll(all);
            all.addAll(next);
            frontier = next;
        }

        DecompInterface dec = new DecompInterface();
        dec.openProgram(currentProgram);
        int written = 0;
        for (Function f : all) {
            if (monitor.isCancelled()) {
                break;
            }
            if (f.isThunk() || f.isExternal()) {
                continue;
            }
            written++;
            DecompileResults res = dec.decompileFunction(f, 180, monitor);
            String c = res.decompileCompleted() ? res.getDecompiledFunction().getC()
                    : "// decompilation failed: " + res.getErrorMessage();
            File file = new File(out, f.getEntryPoint() + "_" + safe(f.getName(true)) + ".c");
            try (PrintWriter w = new PrintWriter(file, "UTF-8")) {
                w.println("// " + f.getName(true) + " @ " + f.getEntryPoint() + (start.contains(f) ? "  [requested]" : ""));
                w.println("// callers: " + names(f.getCallingFunctions(monitor)));
                w.println("// callees: " + names(f.getCalledFunctions(monitor)));
                w.println();
                w.println(c);
            }
        }
        dec.dispose();
        println("decompiled " + written + " functions -> " + out);
    }

    private Function real(Function f) {
        if (f.isThunk()) {
            Function t = f.getThunkedFunction(true);
            if (t != null) {
                return t;
            }
        }
        return f;
    }

    // callers of f, looking through thunks that jump to f
    private Set<Function> callers(Function f) {
        Set<Function> result = new LinkedHashSet<>();
        for (Function c : f.getCallingFunctions(monitor)) {
            if (c.isThunk()) {
                result.addAll(c.getCallingFunctions(monitor));
            } else {
                result.add(c);
            }
        }
        for (Address thunk : f.getFunctionThunkAddresses(true) == null ? new Address[0] : f.getFunctionThunkAddresses(true)) {
            Function t = getFunctionAt(thunk);
            if (t != null) {
                for (Function c : t.getCallingFunctions(monitor)) {
                    if (!c.isThunk()) {
                        result.add(c);
                    }
                }
            }
        }
        return result;
    }

    static String safe(String s) {
        String r = s.replaceAll("[^A-Za-z0-9_.-]", "_");
        return r.length() > 80 ? r.substring(0, 80) : r;
    }

    static String names(Set<Function> fs) {
        StringBuilder sb = new StringBuilder();
        for (Function f : fs) {
            if (sb.length() > 0) {
                sb.append(", ");
            }
            sb.append(f.getName(true)).append('@').append(f.getEntryPoint());
        }
        return sb.toString();
    }
}
