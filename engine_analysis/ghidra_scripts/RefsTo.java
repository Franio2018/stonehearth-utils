// Lists every reference (calls, jumps, data pointers) to the given functions
// and to the incremental-linking thunks that jump to them, with the
// containing function and, for data references, nearby strings
// (useful to find Lua bindings and command tables that point at a function).
//
// Headless args: <out_file.tsv> <address> [<address> ...]
// @category Stonehearth

import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Function;
import ghidra.program.model.symbol.Reference;

import java.io.File;
import java.io.PrintWriter;
import java.util.*;

public class RefsTo extends GhidraScript {

    @Override
    protected void run() throws Exception {
        String[] args = getScriptArgs();
        if (args.length < 2) {
            printerr("usage: RefsTo.java <out_file.tsv> <address> ...");
            return;
        }
        try (PrintWriter w = new PrintWriter(new File(args[0]), "UTF-8")) {
            w.println("target\tvia\tref_from\tref_type\tin_function\tnearby_strings");
            for (int i = 1; i < args.length; i++) {
                Function target = getFunctionContaining(toAddr(args[i]));
                if (target == null) {
                    printerr("no function at " + args[i]);
                    continue;
                }
                List<Address> entries = new ArrayList<>();
                entries.add(target.getEntryPoint());
                Address[] thunks = target.getFunctionThunkAddresses(true);
                if (thunks != null) {
                    entries.addAll(Arrays.asList(thunks));
                }
                int n = 0;
                for (Address e : entries) {
                    for (Reference r : getReferencesTo(e)) {
                        Address from = r.getFromAddress();
                        Function in = getFunctionContaining(from);
                        if (in != null && in.isThunk() && in.getEntryPoint().equals(from)) {
                            continue; // the thunk's own jump, already covered by listing the thunk
                        }
                        w.println(target.getEntryPoint() + "\t" + e + "\t" + from + "\t" + r.getReferenceType()
                                + "\t" + (in == null ? "-" : in.getName(true) + "@" + in.getEntryPoint())
                                + "\t" + (in == null ? nearbyStrings(from) : ""));
                        n++;
                    }
                }
                println(target.getName(true) + "@" + target.getEntryPoint() + ": " + n + " references");
            }
        }
    }

    // strings referenced from data within +-0x40 of a data reference (e.g. a name next to a function pointer)
    private String nearbyStrings(Address a) {
        StringBuilder sb = new StringBuilder();
        Address lo = a.subtract(0x40);
        Address hi = a.add(0x40);
        for (Address p = lo; p.compareTo(hi) <= 0; p = p.add(8)) {
            Data d = getDataAt(p);
            if (d == null) {
                continue;
            }
            for (Reference r : d.getReferencesFrom()) {
                Data s = getDataAt(r.getToAddress());
                if (s != null && s.hasStringValue()) {
                    if (sb.length() > 0) {
                        sb.append(" | ");
                    }
                    sb.append(s.getValue());
                }
            }
        }
        return sb.toString();
    }
}
