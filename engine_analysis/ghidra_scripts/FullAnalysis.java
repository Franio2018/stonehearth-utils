// Pre-script for the full analysis: turns on "Decompiler Parameter ID", which
// is off by default for this PE in Ghidra 12.2. It decompiles every function
// to recover parameter counts and types, which makes all later pseudocode
// clearer, at the cost of hours of analysis and much more memory.
// Prints each option's value before and after, so the log shows what changed.
// @category Stonehearth

import ghidra.app.script.GhidraScript;

import java.util.Map;

public class FullAnalysis extends GhidraScript {

    private static final String[] ON = {
        "Decompiler Parameter ID",
    };

    @Override
    protected void run() throws Exception {
        Map<String, String> opts = getCurrentAnalysisOptionsAndValues(currentProgram);
        for (String name : ON) {
            if (!opts.containsKey(name)) {
                printerr("analysis option not present: " + name);
                continue;
            }
            String before = opts.get(name);
            setAnalysisOption(currentProgram, name, "true");
            String after = getCurrentAnalysisOptionsAndValues(currentProgram).get(name);
            println("analysis option '" + name + "': " + before + " -> " + after);
        }
    }
}
