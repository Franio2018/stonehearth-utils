// etl_report: turns the WPR recordings of record_wpr.ps1 into small tables of
// engine functions, using a function table exported by ExportFunctions.java.
//
//   dotnet run -c Release -- --cpu cpu.etl --heap heap_snapshots.etl
//                            --functions functions.tsv --out <dir> [--pid N] [--module stonehearthd.dll]
//                            [--from HH:mm:ss[.fff]] [--to HH:mm:ss[.fff]]
//
// --from / --to keep only CPU samples taken between those local wall-clock
// times (e.g. a silent gap in stonehearth.log); the CPU summary then also lists
// every process's share of that window (is the antivirus or the indexer busy?).
//
// CPU (cpu.etl): samples of the game process by module and by engine function,
// exclusive (where the sample landed) and inclusive (anywhere on the stack).
// Heap (heap_snapshots.etl): allocations alive in the last snapshot, grouped by
// allocation site = first engine function on the allocation stack that is not
// a generic allocator, with bytes alive and bytes new since the first snapshot
// (= allocated between the snapshots and never freed: the leak candidates).
//
// Output files hold function addresses, names (FUN_...) and numbers only.

using System.Globalization;
using System.Text;
using Microsoft.Windows.EventTracing;
using Microsoft.Windows.EventTracing.Cpu;
using Microsoft.Windows.EventTracing.Memory;
using Microsoft.Windows.EventTracing.Processes;
using Microsoft.Windows.EventTracing.Symbols;

static class EtlReport
{
    static string Module = "stonehearthd.dll";
    static TimeSpan? From, To;   // local time of day
    static FunctionTable Functions = null!;
    const int Top = 40;

    // Modules whose frames are skipped when looking for "who allocated".
    static readonly HashSet<string> AllocatorModules = new(StringComparer.OrdinalIgnoreCase)
    {
        "ntdll.dll", "kernelbase.dll", "kernel32.dll", "ucrtbase.dll", "msvcr120.dll", "msvcp120.dll",
        "vcruntime140.dll", "msvcp140.dll", "tbbmalloc.dll",
    };

    static int Main(string[] args)
    {
        string? cpu = null, heap = null, functions = null, outDir = null;
        int? pid = null;
        var lookups = new List<long>();
        for (int i = 0; i < args.Length; i++)
        {
            string Next() => i + 1 < args.Length ? args[++i] : throw new ArgumentException($"missing value for {args[i]}");
            switch (args[i])
            {
                case "--cpu": cpu = Next(); break;
                case "--heap": heap = Next(); break;
                case "--functions": functions = Next(); break;
                case "--out": outDir = Next(); break;
                case "--pid": pid = int.Parse(Next(), CultureInfo.InvariantCulture); break;
                case "--module": Module = Next(); break;
                case "--lookup": lookups.Add(long.Parse(Next().Replace("0x", ""), NumberStyles.HexNumber)); break;
                case "--from": From = TimeSpan.Parse(Next(), CultureInfo.InvariantCulture); break;
                case "--to": To = TimeSpan.Parse(Next(), CultureInfo.InvariantCulture); break;
                default: Console.Error.WriteLine($"unknown argument {args[i]}"); return 2;
            }
        }
        if (functions != null && lookups.Count > 0)
        {
            // self-check: --lookup <rva in hex> prints the function containing it
            Functions = FunctionTable.Load(functions);
            foreach (var r in lookups) Console.WriteLine($"rva {r:x} -> {Functions.Lookup(r)}");
            return 0;
        }
        if (functions == null || outDir == null || (cpu == null && heap == null))
        {
            Console.Error.WriteLine("usage: etl_report --functions functions.tsv --out <dir> [--cpu cpu.etl] [--heap heap.etl] [--pid N] [--module stonehearthd.dll] [--from HH:mm:ss] [--to HH:mm:ss]");
            return 2;
        }
        Directory.CreateDirectory(outDir);
        Functions = FunctionTable.Load(functions);
        Log($"function table: {Functions.Count} ranges");

        var summary = new StringBuilder();
        if (cpu != null) summary.Append(Cpu(cpu, pid, outDir));
        if (heap != null) summary.Append(Heap(heap, pid, outDir));
        File.WriteAllText(Path.Combine(outDir, "summary.txt"), summary.ToString());
        Console.WriteLine();
        Console.WriteLine(summary);
        Log($"done -> {outDir}");
        return 0;
    }

    static void Log(string msg) => Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] {msg}");

    static bool InWindow(ICpuSample s)
    {
        if (From == null && To == null) return true;
        var t = s.Timestamp.DateTimeOffset.ToLocalTime().TimeOfDay;
        return (From == null || t >= From) && (To == null || t <= To);
    }

    static ITraceProcessor Open(string path) => TraceProcessor.Create(path, new TraceProcessorSettings
    {
        AllowLostEvents = true,
        AllowTimeInversion = true,
        SuppressFirstTimeSetupMessage = true,
    });

    // Label of one stack frame: engine function, or module name.
    static (bool engine, string label) Label(IImage? image, long rva)
    {
        if (image == null) return (false, "[unknown]");
        if (string.Equals(image.FileName, Module, StringComparison.OrdinalIgnoreCase))
            return (true, Functions.Lookup(rva));
        return (false, "[" + image.FileName.ToLowerInvariant() + "]");
    }

    // ------------------------------------------------------------------ CPU
    static string Cpu(string path, int? pidArg, string outDir)
    {
        Log($"CPU: processing {path} (can take minutes)");
        using var trace = Open(path);
        var data = trace.UseCpuSamplingData();
        trace.Process();
        var all = data.Result.Samples;
        Log($"CPU: {all.Count} samples in trace");
        var samples = all.Where(InWindow).ToList();
        var procs = new Dictionary<string, long>();
        foreach (var s in samples) Add(procs, s.Process?.ImageName ?? "[unknown]");
        if (From != null || To != null) Log($"CPU: {samples.Count} samples between {From} and {To}");

        int pid = pidArg ?? samples
            .Where(s => s.Process != null && s.Image != null && string.Equals(s.Image.FileName, Module, StringComparison.OrdinalIgnoreCase))
            .GroupBy(s => s.Process!.Id).OrderByDescending(g => g.Count()).Select(g => g.Key).FirstOrDefault();
        if (pid == 0) return $"CPU: no samples in {Module}; is the game in this trace?\n";

        var modExcl = new Dictionary<string, long>();
        var modIncl = new Dictionary<string, long>();
        var fnExcl = new Dictionary<string, long>();
        var fnIncl = new Dictionary<string, long>();
        var threads = new Dictionary<int, long>();
        var threadEngine = new Dictionary<int, long>();
        long total = 0, ipFirst = 0, ipLast = 0, stacked = 0;
        // samples with a stack, overall and per thread: inclusive % are of these (WPR stops
        // capturing stacks at "wpr -stop" while sampling goes on until the file is closed)
        var tStacked = new Dictionary<int, long>();
        var seen = new HashSet<string>();
        // per thread: module exclusive, engine function exclusive / inclusive
        var tModExcl = new Dictionary<int, Dictionary<string, long>>();
        var tFnExcl = new Dictionary<int, Dictionary<string, long>>();
        var tFnIncl = new Dictionary<int, Dictionary<string, long>>();

        foreach (var s in samples)
        {
            if (s.Process?.Id != pid) continue;
            total++;
            int tid = s.Thread?.Id ?? 0;
            Add(threads, tid);

            long ip = s.InstructionPointer.Value;
            var img = s.Image;
            long rva = img == null ? 0 : ip - img.AddressRange.BaseAddress.Value;
            var (engine, label) = Label(img, rva);
            Add(modExcl, engine ? "[" + Module + "]" : label);
            AddT(tModExcl, tid, engine ? "[" + Module + "]" : label);
            if (engine) { Add(fnExcl, label); Add(threadEngine, tid); AddT(tFnExcl, tid, label); }

            seen.Clear();
            var frames = s.Stack?.Frames;
            if (frames == null || frames.Count == 0) continue;
            stacked++;
            Add(tStacked, tid);
            if (frames.Count > 0)
            {
                if (frames[0].HasValue && frames[0].Address.Value == ip) ipFirst++;
                else if (frames[frames.Count - 1].HasValue && frames[frames.Count - 1].Address.Value == ip) ipLast++;
            }
            foreach (var f in frames)
            {
                if (!f.HasValue) continue;
                var (e, l) = Label(f.Image, f.RelativeVirtualAddress.Value);
                string mod = e ? "[" + Module + "]" : l;
                if (seen.Add("m" + mod)) Add(modIncl, mod);
                if (e && seen.Add(l)) { Add(fnIncl, l); AddT(tFnIncl, tid, l); }
            }
        }

        var busiest = threads.OrderByDescending(kv => kv.Value).Take(ThreadDetail).Select(kv => kv.Key).ToList();
        foreach (int tid in busiest)
        {
            var fe = tFnExcl.GetValueOrDefault(tid) ?? new();
            var fi = tFnIncl.GetValueOrDefault(tid) ?? new();
            long tt = Get(threads, tid), ts = Get(tStacked, tid);
            WriteTable(Path.Combine(outDir, $"cpu_thread_{tid}_functions.tsv"),
                "function\texclusive\texclusive_pct_of_thread\tinclusive\tinclusive_pct_of_thread",
                fe.Keys.Union(fi.Keys).OrderByDescending(k => Get(fi, k)).Select(k =>
                    $"{k}\t{Get(fe, k)}\t{Pct(Get(fe, k), tt)}\t{Get(fi, k)}\t{Pct(Get(fi, k), ts)}"));
        }

        WriteTable(Path.Combine(outDir, "cpu_modules.tsv"), "module\texclusive\texclusive_pct\tinclusive\tinclusive_pct",
            modExcl.Keys.Union(modIncl.Keys).OrderByDescending(k => Get(modExcl, k)).Select(k =>
                $"{k}\t{Get(modExcl, k)}\t{Pct(Get(modExcl, k), total)}\t{Get(modIncl, k)}\t{Pct(Get(modIncl, k), stacked)}"));
        WriteTable(Path.Combine(outDir, "cpu_functions.tsv"), "function\texclusive\texclusive_pct\tinclusive\tinclusive_pct",
            fnExcl.Keys.Union(fnIncl.Keys).OrderByDescending(k => Get(fnIncl, k)).Select(k =>
                $"{k}\t{Get(fnExcl, k)}\t{Pct(Get(fnExcl, k), total)}\t{Get(fnIncl, k)}\t{Pct(Get(fnIncl, k), stacked)}"));
        WriteTable(Path.Combine(outDir, "cpu_threads.tsv"), "thread_id\tsamples\tpct\tengine_exclusive",
            threads.OrderByDescending(kv => kv.Value).Select(kv =>
                $"{kv.Key}\t{kv.Value}\t{Pct(kv.Value, total)}\t{Get(threadEngine, kv.Key)}"));

        var sb = new StringBuilder();
        if (From != null || To != null)
            sb.AppendLine($"== window {From?.ToString() ?? "start"} .. {To?.ToString() ?? "end"} (local time)");
        sb.AppendLine($"== CPU: pid {pid}, {total} samples (~1 ms each)");
        long allProcs = procs.Values.Sum();
        sb.AppendLine("-- processes in the window (samples, % of all samples)");
        foreach (var kv in procs.OrderByDescending(kv => kv.Value).Take(12))
            sb.AppendLine($"  {kv.Key,-28} {kv.Value,9}  {Pct(kv.Value, allProcs),6}%");
        sb.AppendLine($"  stacks on {stacked} of {total} samples ({Pct(stacked, total)}%); exclusive % are of all samples, inclusive % of samples with stacks");
        sb.AppendLine($"  stack order check: sampled address is the first frame in {ipFirst} samples, the last frame in {ipLast}");
        sb.AppendLine("-- modules (exclusive % / inclusive %)");
        foreach (var k in modExcl.OrderByDescending(kv => kv.Value).Take(12).Select(kv => kv.Key))
            sb.AppendLine($"  {Pct(Get(modExcl, k), total),6}  {Pct(Get(modIncl, k), stacked),6}  {k}");
        sb.AppendLine("-- engine functions by exclusive time (where the CPU was)");
        foreach (var kv in fnExcl.OrderByDescending(kv => kv.Value).Take(Top))
            sb.AppendLine($"  {Pct(kv.Value, total),6}  incl {Pct(Get(fnIncl, kv.Key), stacked),6}  {kv.Key}");
        sb.AppendLine("-- engine functions by inclusive time (on the stack)");
        foreach (var kv in fnIncl.OrderByDescending(kv => kv.Value).Take(Top))
            sb.AppendLine($"  {Pct(kv.Value, stacked),6}  excl {Pct(Get(fnExcl, kv.Key), total),6}  {kv.Key}");
        sb.AppendLine("-- busiest threads (samples %, engine-exclusive samples)");
        foreach (var kv in threads.OrderByDescending(kv => kv.Value).Take(8))
            sb.AppendLine($"  {Pct(kv.Value, total),6}  tid {kv.Key}  engine {Get(threadEngine, kv.Key)}");
        foreach (int tid in busiest)
        {
            long tt = Get(threads, tid), ts = Get(tStacked, tid);
            var me = tModExcl.GetValueOrDefault(tid) ?? new();
            var fe = tFnExcl.GetValueOrDefault(tid) ?? new();
            var fi = tFnIncl.GetValueOrDefault(tid) ?? new();
            sb.AppendLine($"-- thread {tid}: {tt} samples ({Pct(tt, total)}% of the process); {ts} with stacks; exclusive % below are of the thread's samples, inclusive % of those with stacks");
            sb.AppendLine("   modules (exclusive): " + string.Join(", ",
                me.OrderByDescending(kv => kv.Value).Take(8).Select(kv => $"{kv.Key} {Pct(kv.Value, tt)}")));
            sb.AppendLine("   engine functions by exclusive time:");
            foreach (var kv in fe.OrderByDescending(kv => kv.Value).Take(15))
                sb.AppendLine($"     {Pct(kv.Value, tt),6}  incl {Pct(Get(fi, kv.Key), ts),6}  {kv.Key}");
            sb.AppendLine("   engine functions by inclusive time:");
            foreach (var kv in fi.OrderByDescending(kv => kv.Value).Take(25))
                sb.AppendLine($"     {Pct(kv.Value, ts),6}  excl {Pct(Get(fe, kv.Key), tt),6}  {kv.Key}");
        }
        sb.AppendLine();
        return sb.ToString();
    }

    const int ThreadDetail = 4;   // threads that get their own function breakdown

    static void AddT(Dictionary<int, Dictionary<string, long>> d, int tid, string k)
    {
        if (!d.TryGetValue(tid, out var m)) d[tid] = m = new Dictionary<string, long>();
        Add(m, k);
    }

    // ------------------------------------------------------------------ heap
    sealed class Site { public long Bytes, Count, NewBytes, NewCount; }

    static string Heap(string path, int? pidArg, string outDir)
    {
        Log($"heap: processing {path} (can take minutes)");
        using var trace = Open(path);
        var data = trace.UseHeapSnapshots();
        trace.Process();
        var snaps = data.Result.Snapshots;
        Log($"heap: {snaps.Count} snapshots: " + string.Join(", ", snaps.Select(s => $"#{s.Index} pid {s.ProcessId} {s.Allocations.Count} allocations")));
        if (pidArg != null) snaps = snaps.Where(s => s.ProcessId == pidArg).ToList();
        if (snaps.Count == 0) return "heap: no snapshots for that process\n";
        var ordered = snaps.OrderBy(s => s.Index).ToList();
        var first = ordered.First();
        var last = ordered.Last();

        var before = new HashSet<(long, long)>();
        if (first != last)
            foreach (var a in first.Allocations) before.Add((a.AllocationAddress.Value, a.Size.Bytes));

        var images = last.Process?.Images ?? new List<IImage>();
        var sites = new Dictionary<string, Site>();
        var chains = new Dictionary<string, Site>();
        var modules = new Dictionary<string, Site>();
        long totalBytes = 0, totalNew = 0, noStack = 0;

        // Frame order is not documented. Decide it from the thread-start frames:
        // every thread begins in ntdll (RtlUserThreadStart) then kernel32
        // (BaseThreadInitThunk), so [ntdll, kernel32, ...] is root-first and
        // [..., kernel32, ntdll] is innermost-first.
        int rootFirst = 0, topFirst = 0;
        foreach (var a in last.Allocations.Take(50000))
        {
            var o = Orientation(FrameLabels(a, images));
            if (o > 0) rootFirst++; else if (o < 0) topFirst++;
        }
        bool defaultRootFirst = rootFirst >= topFirst;
        int guessed = 0;

        foreach (var a in last.Allocations)
        {
            long size = a.Size.Bytes;
            bool isNew = first != last && !before.Contains((a.AllocationAddress.Value, size));
            totalBytes += size;
            if (isNew) totalNew += size;

            var labels = FrameLabels(a, images);
            if (labels.Count == 0) noStack++;
            int orientation = Orientation(labels);
            if (orientation == 0) guessed++;
            if (orientation > 0 || (orientation == 0 && defaultRootFirst)) labels.Reverse();   // now innermost first
            // site: first frame that is not inside a generic allocator
            string site = "[no stack]";
            var chain = new List<string>();
            foreach (var (engine, label) in labels)
            {
                if (!engine && AllocatorModules.Contains(label.Trim('[', ']'))) continue;
                if (engine && IsGenericAllocator(label)) continue;
                if (chain.Count == 0) site = label;
                if (chain.Count == 0 || chain[^1] != label) chain.Add(label);
                if (chain.Count == ChainLength) break;
            }
            string mod = site.StartsWith('[') ? site : "[" + Module + "]";
            Bump(sites, site, size, isNew);
            Bump(chains, string.Join(" < ", chain), size, isNew);
            Bump(modules, mod, size, isNew);
        }

        string header = "key\tbytes_alive\tallocations_alive\tbytes_new\tallocations_new";
        IEnumerable<string> Rows(Dictionary<string, Site> d) => d.OrderByDescending(kv => kv.Value.NewBytes)
            .Select(kv => $"{kv.Key}\t{kv.Value.Bytes}\t{kv.Value.Count}\t{kv.Value.NewBytes}\t{kv.Value.NewCount}");
        WriteTable(Path.Combine(outDir, "heap_sites.tsv"), header, Rows(sites));
        WriteTable(Path.Combine(outDir, "heap_chains.tsv"), header, Rows(chains));
        WriteTable(Path.Combine(outDir, "heap_modules.tsv"), header, Rows(modules));

        var sb = new StringBuilder();
        sb.AppendLine($"== heap: snapshots #{first.Index} and #{last.Index} of pid {last.ProcessId}, {(last.Timestamp - first.Timestamp).TotalSeconds:F0} s apart");
        sb.AppendLine($"  tracked allocations alive in #{last.Index}: {last.Allocations.Count} = {Mb(totalBytes)}; new since #{first.Index} and still alive: {Mb(totalNew)}; without stack: {noStack}");
        sb.AppendLine($"  stack order (sample of 50000): root-first {rootFirst}, innermost-first {topFirst}; undecided stacks treated as {(defaultRootFirst ? "root-first" : "innermost-first")}: {guessed}");
        sb.AppendLine("-- modules by new bytes");
        foreach (var kv in modules.OrderByDescending(kv => kv.Value.NewBytes).Take(10))
            sb.AppendLine($"  new {Mb(kv.Value.NewBytes),10}  alive {Mb(kv.Value.Bytes),10}  {kv.Key}");
        sb.AppendLine("-- allocation sites by new bytes (leak candidates)");
        foreach (var kv in sites.OrderByDescending(kv => kv.Value.NewBytes).Take(Top))
            sb.AppendLine($"  new {Mb(kv.Value.NewBytes),10} ({kv.Value.NewCount} allocs)  alive {Mb(kv.Value.Bytes),10}  {kv.Key}");
        sb.AppendLine($"-- call chains by new bytes (allocation site < its caller < ..., up to {ChainLength} frames)");
        foreach (var kv in chains.OrderByDescending(kv => kv.Value.NewBytes).Take(Top))
            sb.AppendLine($"  new {Mb(kv.Value.NewBytes),10}  {kv.Key}");
        sb.AppendLine();
        return sb.ToString();
    }

    const int ChainLength = 8;

    // +1 root-first, -1 innermost-first, 0 undecided
    static int Orientation(List<(bool engine, string label)> labels)
    {
        int n = labels.Count;
        if (n >= 3 && labels[0].label == "[ntdll.dll]" && labels[1].label == "[kernel32.dll]") return 1;
        if (n >= 3 && labels[n - 1].label == "[ntdll.dll]" && labels[n - 2].label == "[kernel32.dll]") return -1;
        return 0;
    }

    static bool IsGenericAllocator(string label) =>
        label.Contains("operator_new", StringComparison.OrdinalIgnoreCase) ||
        label.Contains("malloc", StringComparison.OrdinalIgnoreCase) ||
        label.Contains("_Allocate", StringComparison.Ordinal);

    // Frames of an allocation stack in the order the trace gives them, as (is_engine, label).
    static List<(bool engine, string label)> FrameLabels(IHeapAllocation a, IReadOnlyList<IImage> images)
    {
        var result = new List<(bool engine, string label)>();
        var frames = a.Stack?.Frames;
        if (frames != null && frames.Count > 0)
        {
            foreach (var f in frames)
                if (f.HasValue) result.Add(Label(f.Image, f.RelativeVirtualAddress.Value));
            return result;
        }
        var ips = a.StackInstructionPointers;
        if (ips == null) return result;
        foreach (var ip in ips)
        {
            long v = ip.Value;
            var img = images.FirstOrDefault(i => v >= i.AddressRange.BaseAddress.Value && v < i.AddressRange.LimitAddress.Value);
            result.Add(Label(img, img == null ? 0 : v - img.AddressRange.BaseAddress.Value));
        }
        return result;
    }

    // ------------------------------------------------------------------ helpers
    static void Add<K>(Dictionary<K, long> d, K k) where K : notnull => d[k] = d.TryGetValue(k, out var v) ? v + 1 : 1;
    static long Get<K>(Dictionary<K, long> d, K k) where K : notnull => d.TryGetValue(k, out var v) ? v : 0;
    static void Bump(Dictionary<string, Site> d, string k, long size, bool isNew)
    {
        if (!d.TryGetValue(k, out var s)) d[k] = s = new Site();
        s.Bytes += size; s.Count++;
        if (isNew) { s.NewBytes += size; s.NewCount++; }
    }
    static string Pct(long n, long total) => total == 0 ? "0" : (100.0 * n / total).ToString("F2", CultureInfo.InvariantCulture);
    static string Mb(long bytes) => (bytes / 1048576.0).ToString("F1", CultureInfo.InvariantCulture) + " MB";
    static void WriteTable(string path, string header, IEnumerable<string> rows)
    {
        using var w = new StreamWriter(path, false, new UTF8Encoding(false));
        w.WriteLine(header);
        foreach (var r in rows) w.WriteLine(r);
    }
}

// Sorted RVA ranges from ExportFunctions.java, looked up by binary search.
sealed class FunctionTable
{
    long[] _start = [], _end = [];
    string[] _label = [];
    public int Count => _start.Length;

    public static FunctionTable Load(string path)
    {
        var rows = new List<(long s, long e, string label)>();
        long imageBase = 0x180000000L;
        foreach (var line in File.ReadLines(path))
        {
            if (line.StartsWith("# image_base"))
            {
                imageBase = long.Parse(line.Split('\t')[1], NumberStyles.HexNumber);
                continue;
            }
            if (line.StartsWith('#') || line.StartsWith("range_start")) continue;
            var p = line.Split('\t');
            if (p.Length < 4) continue;
            long s = long.Parse(p[0], NumberStyles.HexNumber), e = long.Parse(p[1], NumberStyles.HexNumber);
            long entry = long.Parse(p[2], NumberStyles.HexNumber);
            rows.Add((s, e, $"{p[3]}@{imageBase + entry:x}"));
        }
        rows.Sort((a, b) => a.s.CompareTo(b.s));
        return new FunctionTable
        {
            _start = rows.Select(r => r.s).ToArray(),
            _end = rows.Select(r => r.e).ToArray(),
            _label = rows.Select(r => r.label).ToArray(),
        };
    }

    public string Lookup(long rva)
    {
        int i = Array.BinarySearch(_start, rva);
        if (i < 0) i = ~i - 1;
        if (i >= 0 && rva <= _end[i]) return _label[i];
        return $"rva_{rva:x}";
    }
}
