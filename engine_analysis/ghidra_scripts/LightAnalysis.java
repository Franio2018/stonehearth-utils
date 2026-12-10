// Pre-script for importing big binaries on a machine with little RAM:
// turns off analyzers that decompile every function up front. Functions are
// decompiled on demand by the other scripts, so nothing needed is lost.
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
            if (opts.containsKey(name)) {
                setAnalysisOption(currentProgram, name, "false");
                println("analysis option off: " + name);
            } else {
                println("analysis option not present: " + name);
            }
        }
    }
}
