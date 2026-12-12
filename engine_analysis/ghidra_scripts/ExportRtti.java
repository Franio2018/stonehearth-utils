// Lists C++ classes recovered from MSVC RTTI (Ghidra's RTTI analyzer names
// them during auto-analysis) with their vftable addresses and virtual methods.
//
// Headless args: <out_file.tsv> [<filter substring, case-insensitive>]
//   e.g.  ExportRtti.java C:/Users/Franek/re/out/classes.tsv
//         ExportRtti.java C:/Users/Franek/re/out/topology_classes.tsv topology
//
// Columns: class, vftable, slots, then the first virtual methods as
// name@address (the first slot of a polymorphic class is usually its
// destructor, which tells where instances are freed).
// @category Stonehearth

import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;
import ghidra.program.model.mem.Memory;
import ghidra.program.model.symbol.Symbol;
import ghidra.program.model.symbol.SymbolIterator;

import java.io.File;
import java.io.PrintWriter;
import java.util.*;

public class ExportRtti extends GhidraScript {

    private static final int MAX_SLOTS = 64;
    private static final int SHOW_SLOTS = 8;

    @Override
    protected void run() throws Exception {
        String[] args = getScriptArgs();
        if (args.length < 1) {
            printerr("usage: ExportRtti.java <out_file.tsv> [<filter>]");
            return;
        }
        String filter = args.length > 1 ? args[1].toLowerCase() : null;
        int ptr = currentProgram.getDefaultPointerSize();
        Memory mem = currentProgram.getMemory();

        TreeMap<String, String> rows = new TreeMap<>();
        SymbolIterator syms = currentProgram.getSymbolTable().getSymbols("vftable");
        while (syms.hasNext() && !monitor.isCancelled()) {
            Symbol s = syms.next();
            String cls = s.getParentNamespace().getName(true);
            if (filter != null && !cls.toLowerCase().contains(filter)) {
                continue;
            }
            Address vt = s.getAddress();
            List<String> slots = new ArrayList<>();
            for (int i = 0; i < MAX_SLOTS; i++) {
                Address target;
                try {
                    long v = ptr == 8 ? mem.getLong(vt.add((long) i * ptr)) : (mem.getInt(vt.add((long) i * ptr)) & 0xffffffffL);
                    target = toAddr(v);
                } catch (Exception e) {
                    break;
                }
                Function f = getFunctionAt(target);
                if (f == null) {
                    break; // end of the table: next entry is not a function
                }
                if (i > 0 && getSymbolAt(vt.add((long) i * ptr)) != null) {
                    break; // the next vftable starts here
                }
                slots.add(f.getName() + "@" + target);
            }
            String shown = String.join(", ", slots.subList(0, Math.min(SHOW_SLOTS, slots.size())));
            rows.put(cls + "\t" + vt, cls + "\t" + vt + "\t" + slots.size() + "\t" + shown);
        }

        try (PrintWriter w = new PrintWriter(new File(args[0]), "UTF-8")) {
            w.println("class\tvftable\tslots\tfirst_virtuals");
            for (String row : rows.values()) {
                w.println(row);
            }
        }
        println("classes with vftables" + (filter == null ? "" : " matching '" + filter + "'") + ": "
                + rows.size() + " -> " + args[0]);
    }
}
