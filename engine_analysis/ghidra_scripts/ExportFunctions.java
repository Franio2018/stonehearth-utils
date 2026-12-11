// Exports the address ranges of every function as RVAs, so tools outside
// Ghidra (engine_analysis/etl_report) can map addresses from traces to
// functions. A function with a split body gets one row per range.
//
// Headless args: <out_file.tsv>
// Columns: range_start_rva, range_end_rva (inclusive), entry_rva, name   (hex RVAs)
// @category Stonehearth

import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressRange;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.FunctionIterator;

import java.io.File;
import java.io.PrintWriter;

public class ExportFunctions extends GhidraScript {

    @Override
    protected void run() throws Exception {
        String[] args = getScriptArgs();
        if (args.length < 1) {
            printerr("usage: ExportFunctions.java <out_file.tsv>");
            return;
        }
        Address base = currentProgram.getImageBase();
        int functions = 0;
        int rows = 0;
        try (PrintWriter w = new PrintWriter(new File(args[0]), "UTF-8")) {
            w.println("# image_base\t" + base);
            w.println("range_start_rva\trange_end_rva\tentry_rva\tname");
            FunctionIterator it = currentProgram.getFunctionManager().getFunctions(true);
            while (it.hasNext() && !monitor.isCancelled()) {
                Function f = it.next();
                if (f.isExternal()) {
                    continue;
                }
                long entry = f.getEntryPoint().subtract(base);
                String name = f.getName(true).replace('\t', ' ');
                for (AddressRange r : f.getBody()) {
                    w.printf("%x\t%x\t%x\t%s%n", r.getMinAddress().subtract(base),
                            r.getMaxAddress().subtract(base), entry, name);
                    rows++;
                }
                functions++;
            }
        }
        println("functions: " + functions + ", ranges: " + rows + ", image base " + base + " -> " + args[0]);
    }
}
