// Pre-script for the default (light) analysis: makes sure the analyzers that
// decompile every function up front stay off. In Ghidra 12.2 they are already
// off by default for this PE; the script pins that and logs each option's
// value before and after, so the log shows what actually changed.
// Functions are decompiled on demand by the other scripts.
// @category Stonehearth

import ghidra.app.script.GhidraScript;

import java.util.Map;

public class LightAnalysis extends GhidraScript {

    private static final String[] OFF = {
        "Decompiler Parameter ID",
        "Aggressive Instruction Finder",
    };

    @Override
    protected void run() throws Exception {
        Map<String, String> opts = getCurrentAnalysisOptionsAndValues(currentProgram);
        for (String name : OFF) {
            if (!opts.containsKey(name)) {
                println("analysis option not present: " + name);
                continue;
            }
            String before = opts.get(name);
            setAnalysisOption(currentProgram, name, "false");
            String after = getCurrentAnalysisOptionsAndValues(currentProgram).get(name);
            println("analysis option '" + name + "': " + before + " -> " + after);
        }
    }
}
