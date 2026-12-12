// Finds strings containing the given needles, lists the code that references
// them, and decompiles every referencing function.
//
// Headless args: <out_dir> <needle> [<needle> ...]
//   e.g.  FindStringRefs.java C:/Users/Franek/re/out/map_colors map_colors topology
//
// Writes <out_dir>/refs.tsv (needle, string, string address, reference address,
// function, entry) and <out_dir>/functions/<entry>_<name>.c with callers/callees
// in a header comment. Strings Ghidra did not define (or substrings of longer
// strings) are found by a raw byte search and traced back to the start of the
// enclosing string, so references to the whole string are still found.
// @category Stonehearth

import ghidra.app.decompiler.DecompInterface;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.DataIterator;
import ghidra.program.model.listing.Function;
import ghidra.program.model.mem.Memory;
import ghidra.program.model.mem.MemoryBlock;
import ghidra.program.model.symbol.Reference;

import java.io.File;
import java.io.PrintWriter;
import java.nio.charset.StandardCharsets;
import java.util.*;

public class FindStringRefs extends GhidraScript {

    private static final int MAX_STRING_BACKTRACK = 512;

    @Override
    protected void run() throws Exception {
        String[] args = getScriptArgs();
        if (args.length < 2) {
            printerr("usage: FindStringRefs.java <out_dir> <needle> [<needle> ...]");
            return;
        }
        File out = new File(args[0]);
        File fnDir = new File(out, "functions");
        fnDir.mkdirs();
        List<String> needles = Arrays.asList(args).subList(1, args.length);

        // string start address -> needle that matched
        Map<Address, String> hits = new LinkedHashMap<>();
        Map<Address, String> text = new HashMap<>();

        // 1. strings Ghidra already defined
        DataIterator it = currentProgram.getListing().getDefinedData(true);
        while (it.hasNext() && !monitor.isCancelled()) {
            Data d = it.next();
            if (!d.hasStringValue()) {
                continue;
            }
            Object v = d.getValue();
            String s = v == null ? "" : v.toString();
            for (String n : needles) {
                if (s.contains(n)) {
                    hits.putIfAbsent(d.getAddress(), n);
                    text.put(d.getAddress(), s);
                }
            }
        }

        // 2. raw byte search in initialized memory, for undefined strings
        Memory mem = currentProgram.getMemory();
        for (String n : needles) {
            byte[] pat = n.getBytes(StandardCharsets.US_ASCII);
            for (MemoryBlock b : mem.getBlocks()) {
                if (!b.isInitialized() || b.isExecute()) {
                    continue;
                }
                Address a = b.getStart();
                while (a != null && a.compareTo(b.getEnd()) <= 0 && !monitor.isCancelled()) {
                    Address found = mem.findBytes(a, b.getEnd(), pat, null, true, monitor);
                    if (found == null) {
                        break;
                    }
                    Address start = stringStart(mem, found, b.getStart());
                    if (!hits.containsKey(start)) {
                        hits.put(start, n);
                        text.put(start, readCString(mem, start));
                    }
                    a = found.add(1);
                }
            }
        }
        println("strings matching " + needles + ": " + hits.size());

        DecompInterface dec = new DecompInterface();
        dec.openProgram(currentProgram);
        Set<Function> done = new HashSet<>();
        int refCount = 0;

        try (PrintWriter tsv = new PrintWriter(new File(out, "refs.tsv"), "UTF-8")) {
            tsv.println("needle\tstring\tstring_addr\tref_addr\tfunction\tentry");
            for (Map.Entry<Address, String> e : hits.entrySet()) {
                Address sa = e.getKey();
                Reference[] refs = getReferencesTo(sa);
                String s = text.getOrDefault(sa, "").replace("\t", " ").replace("\n", "\\n");
                if (refs.length == 0) {
                    tsv.println(e.getValue() + "\t" + s + "\t" + sa + "\t-\t-\t-");
                }
                for (Reference r : refs) {
                    Function f = getFunctionContaining(r.getFromAddress());
                    refCount++;
                    tsv.println(e.getValue() + "\t" + s + "\t" + sa + "\t" + r.getFromAddress() + "\t"
                            + (f == null ? "-" : f.getName(true)) + "\t" + (f == null ? "-" : f.getEntryPoint()));
                    if (f != null && done.add(f)) {
                        writeFunction(dec, f, fnDir, "references \"" + s + "\" at " + r.getFromAddress());
                    }
                }
            }
        }
        dec.dispose();
        println("references: " + refCount + ", functions decompiled: " + done.size() + " -> " + out);
    }

    private Address stringStart(Memory mem, Address found, Address blockStart) {
        Address a = found;
        for (int i = 0; i < MAX_STRING_BACKTRACK && a.compareTo(blockStart) > 0; i++) {
            try {
                byte prev = mem.getByte(a.subtract(1));
                if (prev < 0x20 || prev > 0x7e) {
                    break;
                }
            } catch (Exception ex) {
                break;
            }
            a = a.subtract(1);
        }
        return a;
    }

    private String readCString(Memory mem, Address a) {
        StringBuilder sb = new StringBuilder();
        try {
            for (int i = 0; i < 256; i++) {
                byte c = mem.getByte(a.add(i));
                if (c == 0) {
                    break;
                }
                sb.append((char) (c & 0xff));
            }
        } catch (Exception ex) {
            // end of block
        }
        return sb.toString();
    }

    static String safe(String s) {
        String r = s.replaceAll("[^A-Za-z0-9_.-]", "_");
        return r.length() > 80 ? r.substring(0, 80) : r;
    }

    private void writeFunction(DecompInterface dec, Function f, File dir, String why) throws Exception {
        DecompileResults res = dec.decompileFunction(f, 180, monitor);
        String c = res.decompileCompleted() ? res.getDecompiledFunction().getC()
                : "// decompilation failed: " + res.getErrorMessage();
        File file = new File(dir, f.getEntryPoint() + "_" + safe(f.getName(true)) + ".c");
        try (PrintWriter w = new PrintWriter(file, "UTF-8")) {
            w.println("// " + f.getName(true) + " @ " + f.getEntryPoint());
            w.println("// " + why);
            w.println("// callers: " + names(f.getCallingFunctions(monitor)));
            w.println("// callees: " + names(f.getCalledFunctions(monitor)));
            w.println();
            w.println(c);
        }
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
