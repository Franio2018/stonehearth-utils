/*
 * Stonehearth engine patch, loaded as a proxy version.dll.
 *
 * Put the built version.dll into the game's x64 folder (next to
 * Stonehearth.exe and stonehearthd.dll). stonehearthd.dll imports VERSION.dll,
 * and Windows looks in the application folder first, so this DLL is loaded
 * instead of the system one. Every version.dll function is forwarded to the
 * real C:\Windows\System32\version.dll, so the game works as before.
 *
 * On load it checks that stonehearthd.dll is the exact build these patches
 * were made for (PE timestamp and image size) and that every patch site still
 * holds the original bytes. Only if all checks pass are the patches written
 * into the loaded engine in memory. Files on disk are never changed. Results
 * go to stonehearth_patch.log next to Stonehearth.exe.
 *
 * Remove version.dll to go back to the unpatched game. Setting the
 * environment variable STONEHEARTH_PATCH_DISABLE=1 keeps the proxy but
 * applies no patches.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

/* ------------------------------------------------------------------ proxy */

#define VERSION_EXPORTS(X) \
    X(GetFileVersionInfoA) X(GetFileVersionInfoByHandle) X(GetFileVersionInfoExA) \
    X(GetFileVersionInfoExW) X(GetFileVersionInfoSizeA) X(GetFileVersionInfoSizeExA) \
    X(GetFileVersionInfoSizeExW) X(GetFileVersionInfoSizeW) X(GetFileVersionInfoW) \
    X(VerFindFileA) X(VerFindFileW) X(VerInstallFileA) X(VerInstallFileW) \
    X(VerLanguageNameA) X(VerLanguageNameW) X(VerQueryValueA) X(VerQueryValueW)

#define DECLARE_PTR(name) void *p_##name;
VERSION_EXPORTS(DECLARE_PTR)

/* Each export is a jump through the pointer to the real function. */
#define STUB(name) \
    __asm__(".globl " #name "\n" #name ":\n  jmp *p_" #name "(%rip)\n" \
            ".section .drectve\n  .ascii \" -export:" #name "\"\n.text\n");
VERSION_EXPORTS(STUB)

static HMODULE real_version;

static void load_real_version(void)
{
    WCHAR path[MAX_PATH];
    UINT n = GetSystemDirectoryW(path, MAX_PATH);
    if (n == 0 || n > MAX_PATH - 20) {
        return;
    }
    lstrcatW(path, L"\\version.dll");
    real_version = LoadLibraryW(path);
    if (!real_version) {
        return;
    }
#define RESOLVE(name) p_##name = (void *)GetProcAddress(real_version, #name);
    VERSION_EXPORTS(RESOLVE)
}

/* ------------------------------------------------------------------ log */

static WCHAR log_path[MAX_PATH];

static void log_line(const char *fmt, ...)
{
    char line[1024];
    SYSTEMTIME t;
    int n;
    va_list ap;
    HANDLE f;
    DWORD written;

    if (!log_path[0]) {
        return;
    }
    GetLocalTime(&t);
    n = wsprintfA(line, "%04d-%02d-%02d %02d:%02d:%02d [pid %lu] ", t.wYear, t.wMonth, t.wDay,
                  t.wHour, t.wMinute, t.wSecond, GetCurrentProcessId());
    va_start(ap, fmt);
    n += wvsprintfA(line + n, fmt, ap);
    va_end(ap);
    line[n++] = '\r';
    line[n++] = '\n';
    f = CreateFileW(log_path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS,
                    FILE_ATTRIBUTE_NORMAL, NULL);
    if (f != INVALID_HANDLE_VALUE) {
        WriteFile(f, line, (DWORD)n, &written, NULL);
        CloseHandle(f);
    }
}

static void init_log_path(void)
{
    DWORD n = GetModuleFileNameW(NULL, log_path, MAX_PATH);
    if (n == 0 || n >= MAX_PATH) {
        log_path[0] = 0;
        return;
    }
    while (n > 0 && log_path[n - 1] != L'\\') {
        n--;
    }
    log_path[n] = 0;
    if (n + 24 >= MAX_PATH) {
        log_path[0] = 0;
        return;
    }
    lstrcatW(log_path, L"stonehearth_patch.log");
}

/* ------------------------------------------------------------------ patches */

#define ENGINE_TIMESTAMP  0x5C33BC76u      /* stonehearthd.dll, release-949 x64 */
#define ENGINE_IMAGE_SIZE 0x03B31000u

typedef struct {
    const char *name;
    DWORD rva;
    BYTE orig[16];
    BYTE repl[16];
    int len;
} BytePatch;

static const BytePatch byte_patches[] = {
    /* radiant::chromium::Response::ReadResponse (FUN_18029f030):
     *   int left = (int)body.size() - offset;  n = (bytes_to_read <= left) ? bytes_to_read : left;
     * For a UI response of 2 GB or more `left` is negative, the signed
     * CMOVGE picks it, and memcpy gets it sign-extended as the length:
     * it overruns CEF's 32 KB buffer and crashes. CMOVAE compares
     * unsigned, so a huge `left` correctly yields bytes_to_read. */
    { "ReadResponse: compare bytes left unsigned (crash on UI responses >= 2 GB)",
      0x29F097, { 0x48, 0x0F, 0x4D, 0xC2 }, { 0x48, 0x0F, 0x43, 0xC2 }, 4 },
};

#define COUNT(a) (int)(sizeof(a) / sizeof((a)[0]))

static volatile LONG patches_applied = -1;   /* -1 not tried, else number applied */

/* ------------------------------------------------------------------ coalescing
 *
 * The UI long-polls radiant:get_events; the engine appends every event for
 * the UI session to one JSON array (FUN_181108ea0) and get_events returns the
 * whole array at once. Each trace update is a radiant_call_progress event
 * carrying the full JSON of the traced object. When the UI stalls (JS heap,
 * dead renderer), the array grows by every update of every trace and the
 * next response reaches gigabytes (the +4..11 GB spikes and the crashes).
 *
 * Once a session's queue has at least `coalesce_threshold` events (the UI is
 * not keeping up), appending a progress event for a call replaces the older
 * queued progress event of the same call: the new event takes the old one's
 * place in the queue and the old one is freed, so only the latest state is
 * kept. Below the threshold nothing changes.
 *
 * This must cost O(1) per append. The first version walked back through the
 * queue to find the older event; with thousands of events queued that took
 * a whole thread in game (43% of CPU samples) and slowed the UI further.
 * Now a direct-mapped table remembers where each call's last progress event
 * is. Entries are only hints, checked on use, so a stale one (queue drained,
 * slot taken by another call) just means that update is not coalesced.
 *
 * libjson layout in this engine (checked with the engine's own functions
 * in a test harness):
 *   JSONNode            = pointer to internal node; array/object children
 *                         are heap JSONNode holders (operator new(8))
 *   internal +0x00 u8   type (1 string, 2 number, 4 array, 5 object)
 *            +0x08      name (std::string)    +0x30 string value (std::string)
 *            +0x58 f64  number value          +0x60 size_t refcount
 *            +0x90      children: { JSONNode **array; u32 size; u32 capacity; }
 */

typedef struct {
    union { char buf[16]; char *ptr; } u;
    size_t size;
    size_t cap;
} MsvcString;

typedef struct {
    void **array;
    DWORD size;
    DWORD capacity;
} JsonChildren;

#define JI_TYPE(p)     (*(BYTE *)(p))
#define JI_NAME(p)     ((MsvcString *)((BYTE *)(p) + 0x08))
#define JI_STR(p)      ((MsvcString *)((BYTE *)(p) + 0x30))
#define JI_NUM(p)      (*(double *)((BYTE *)(p) + 0x58))
#define JI_REF(p)      (*(size_t *)((BYTE *)(p) + 0x60))
#define JI_CHILDREN(p) (*(JsonChildren **)((BYTE *)(p) + 0x90))
#define JSON_STRING 1
#define JSON_NUMBER 2
#define JSON_ARRAY  4
#define JSON_NODE   5

#define RVA_APPEND_THUNK  0x3689F     /* jmp FUN_181108ea0 (the only way it is called) */
#define RVA_APPEND        0x1108EA0   /* append event to the UI session's queue */
#define RVA_MAP_FIND      0x110B9A0   /* session map find(map, out iterator, key*) */
#define RVA_NODE_RELEASE  0x1B3030    /* JSONNode destructor: drop the internal reference */
#define RVA_OP_DELETE     0x2978      /* engine operator delete */

typedef void (*append_fn)(void *reactor, UINT_PTR session, MsvcString *type, void *event);
typedef void (*map_find_fn)(void *map, void **out_iter, UINT_PTR *key);
typedef void (*node_release_fn)(void *json_node);
typedef void (*op_delete_fn)(void *p);

static append_fn real_append;
static map_find_fn map_find;
static node_release_fn node_release;
static op_delete_fn op_delete;
static LONG coalesce_threshold = 512;
static volatile LONG coalesced_count;

static const char *str_data(const MsvcString *s)
{
    return s->cap >= 16 ? s->u.ptr : s->u.buf;
}

static int str_eq(const MsvcString *s, const char *lit)
{
    size_t n = (size_t)lstrlenA(lit);
    return s->size == n && memcmp(str_data(s), lit, n) == 0;
}

static void *child_named(void *internal, const char *name)
{
    JsonChildren *c = JI_CHILDREN(internal);
    DWORD i;
    if (!c || !c->array) {
        return NULL;
    }
    for (i = 0; i < c->size; i++) {
        void *in = c->array[i] ? *(void **)c->array[i] : NULL;
        if (in && str_eq(JI_NAME(in), name)) {
            return in;
        }
    }
    return NULL;
}

/* call_id of a queued {type: "radiant_call_progress", data: {call_id: N, ...}} event */
static int progress_call_id(void *holder, double *call_id)
{
    void *ev, *t, *d, *c;
    if (!holder || !(ev = *(void **)holder) || JI_TYPE(ev) != JSON_NODE) return 0;
    t = child_named(ev, "type");
    if (!t || JI_TYPE(t) != JSON_STRING || !str_eq(JI_STR(t), "radiant_call_progress")) return 0;
    d = child_named(ev, "data");
    if (!d || JI_TYPE(d) != JSON_NODE) return 0;
    c = child_named(d, "call_id");
    if (!c || JI_TYPE(c) != JSON_NUMBER) return 0;
    *call_id = JI_NUM(c);
    return 1;
}

/* Where the last queued progress event of a call is: queue (array internal
 * node), call_id and index. Hints only, see above. 4-way set associative
 * (16384 sets of 4, least recently used way replaced): a direct-mapped table
 * let two calls sharing a slot evict each other on every update, so about 5%
 * of updates were never coalesced (3,300 live calls, 2026-12-11). */
#define SET_BITS 14
#define WAYS 4
typedef struct {
    void *queue;
    double call_id;
    LONG index;
    unsigned long stamp;
} QueueSlot;
static QueueSlot queue_slots[(1 << SET_BITS) * WAYS];
static unsigned long slot_clock;

static QueueSlot *slot_set(void *queue, double call_id)
{
    unsigned long long h = (unsigned long long)(long long)call_id;
    h ^= (unsigned long long)(UINT_PTR)queue >> 4;
    h *= 0x9E3779B97F4A7C15ull;
    return &queue_slots[(h >> (64 - SET_BITS)) * WAYS];
}

static QueueSlot *slot_find(QueueSlot *set, void *queue, double call_id)
{
    int w;
    for (w = 0; w < WAYS; w++) {
        if (set[w].queue == queue && set[w].call_id == call_id) return &set[w];
    }
    return NULL;
}

static QueueSlot *slot_victim(QueueSlot *set)
{
    int w, best = 0;
    for (w = 0; w < WAYS; w++) {
        if (!set[w].queue) return &set[w];
        if (set[w].stamp < set[best].stamp) best = w;
    }
    return &set[best];
}

/* Optional trace statistics (trace_stats=<seconds> in the ini, 0 = off): every
 * period, log how many progress events were appended in total, how many
 * distinct calls sent them, the longest queue seen, and the 20 calls that
 * sent the most. The UI knows which uri each call id traces
 * (radiant._tracerMap[uri]._call_id). Counts live in a direct-mapped table;
 * a call that loses its slot to another starts counting again ("evictions"). */
#define STAT_BITS 16
typedef struct {
    double call_id;
    LONG count;
} StatSlot;
static StatSlot stat_slots[1 << STAT_BITS];
static LONG trace_stats_seconds;
static LONG stat_progress, stat_evictions, stat_max_queue;
static ULONGLONG stat_since;

static void stats_report(ULONGLONG now)
{
    StatSlot top[20];
    char buf[900];
    int ntop = 0, i, j, len;
    LONG calls = 0;

    for (i = 0; i < (1 << STAT_BITS); i++) {
        StatSlot *s = &stat_slots[i];
        if (s->count <= 0) continue;
        calls++;
        if (ntop < 20 || s->count > top[ntop - 1].count) {
            j = ntop < 20 ? ntop++ : 19;
            while (j > 0 && top[j - 1].count < s->count) {
                top[j] = top[j - 1];
                j--;
            }
            top[j] = *s;
        }
    }
    len = wsprintfA(buf, "trace stats %lus: progress events %ld, calls %ld, evictions %ld, longest queue %ld, top call_id:count",
                    (unsigned long)((now - stat_since) / 1000), stat_progress, calls, stat_evictions, stat_max_queue);
    for (i = 0; i < ntop && len < 860; i++) {
        len += wsprintfA(buf + len, " %ld:%ld", (long)top[i].call_id, top[i].count);
    }
    log_line("%s", buf);
    memset(stat_slots, 0, sizeof(stat_slots));
    stat_progress = stat_evictions = stat_max_queue = 0;
    stat_since = now;
}

static void stats_note(double call_id, LONG queue_length)
{
    unsigned long long h = (unsigned long long)(long long)call_id * 0x9E3779B97F4A7C15ull;
    StatSlot *s = &stat_slots[h >> (64 - STAT_BITS)];
    ULONGLONG now = GetTickCount64();
    if (!stat_since) stat_since = now;
    if (s->count > 0 && s->call_id != call_id) {
        stat_evictions++;
        s->count = 0;
    }
    s->call_id = call_id;
    s->count++;
    stat_progress++;
    if (queue_length > stat_max_queue) stat_max_queue = queue_length;
    if (now - stat_since >= (ULONGLONG)trace_stats_seconds * 1000) stats_report(now);
}

/* Called right after a progress event was appended. If the queue is long and
 * the same call already has a progress event queued, the new event replaces
 * it in place. Returns 1 if an older event was dropped. O(1). */
static int coalesce_queue(void *array_internal, LONG threshold)
{
    JsonChildren *ch;
    QueueSlot *set, *s;
    double cid, other;
    LONG j, n;
    void *victim;

    if (!node_release || !op_delete) return 0;   /* hook not installed */
    if (threshold <= 0 || !array_internal || JI_TYPE(array_internal) != JSON_ARRAY) return 0;
    if (JI_REF(array_internal) != 1) return 0;   /* shared (copy-on-write): leave it alone */
    ch = JI_CHILDREN(array_internal);
    if (!ch || !ch->array) return 0;
    n = (LONG)ch->size;
    if (n < 1 || !progress_call_id(ch->array[n - 1], &cid)) return 0;
    if (trace_stats_seconds > 0) stats_note(cid, n);
    set = slot_set(array_internal, cid);
    s = slot_find(set, array_internal, cid);
    if (s) {
        j = s->index;
        if (n >= threshold && n >= 2 && j >= 0 && j < n - 1
                && progress_call_id(ch->array[j], &other) && other == cid) {
            victim = ch->array[j];
            ch->array[j] = ch->array[n - 1];   /* the newest state takes the old one's place */
            ch->array[n - 1] = NULL;
            ch->size = (DWORD)(n - 1);
            node_release(victim);
            op_delete(victim);
            s->stamp = ++slot_clock;           /* the slot still points at j */
            return 1;
        }
    } else {
        s = slot_victim(set);
    }
    s->queue = array_internal;
    s->call_id = cid;
    s->index = n - 1;
    s->stamp = ++slot_clock;
    return 0;
}

static void hook_append(void *reactor, UINT_PTR session, MsvcString *type, void *event)
{
    void *it[4] = { 0, 0, 0, 0 };
    UINT_PTR key = session;
    void *end;
    LONG n;

    real_append(reactor, session, type, event);
    if (coalesce_threshold <= 0 || !type || !str_eq(type, "radiant_call_progress")) {
        return;
    }
    map_find((BYTE *)reactor + 8, it, &key);
    end = *(void **)((BYTE *)reactor + 0x10);
    if (!it[0] || it[0] == end) {
        return;
    }
    if (coalesce_queue(*(void **)((BYTE *)it[0] + 0x18), coalesce_threshold)) {
        n = InterlockedIncrement(&coalesced_count);
        if (n == 1 || n % 10000 == 0) {
            log_line("coalesced %ld superseded trace updates so far (UI event queue over %ld events)",
                     n, coalesce_threshold);
        }
    }
}

/* Point the engine's jump thunk to FUN_181108ea0 at hook_append, through a
 * jump stub allocated within +-2 GB of the thunk. */
static int install_append_hook(BYTE *base)
{
    BYTE *thunk = base + RVA_APPEND_THUNK;
    BYTE *stub = NULL;
    LONG rel;
    DWORD old;
    INT_PTR delta;
    int k;

    if (thunk[0] != 0xE9 || thunk + 5 + *(LONG *)(thunk + 1) != base + RVA_APPEND) {
        log_line("append thunk at rva %06lx is not 'jmp FUN_181108ea0'. Coalescing not installed.",
                 (DWORD)RVA_APPEND_THUNK);
        return 0;
    }
    for (k = 1; k < 64 && !stub; k++) {   /* search below the module, 16 MB steps */
        BYTE *want = (BYTE *)(((UINT_PTR)base - (UINT_PTR)k * 0x1000000u) & ~(UINT_PTR)0xFFFF);
        stub = (BYTE *)VirtualAlloc(want, 0x1000, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    }
    if (!stub) {
        log_line("no memory near the engine for the hook stub. Coalescing not installed.");
        return 0;
    }
    delta = stub - (thunk + 5);
    if (delta > 0x7FFFFFFF || delta < -(INT_PTR)0x80000000) {
        VirtualFree(stub, 0, MEM_RELEASE);
        log_line("hook stub out of jump range. Coalescing not installed.");
        return 0;
    }
    stub[0] = 0xFF; stub[1] = 0x25; *(DWORD *)(stub + 2) = 0;   /* jmp [rip+0] */
    *(void **)(stub + 6) = (void *)hook_append;
    VirtualProtect(stub, 0x1000, PAGE_EXECUTE_READ, &old);
    FlushInstructionCache(GetCurrentProcess(), stub, 14);

    real_append = (append_fn)(base + RVA_APPEND);
    map_find = (map_find_fn)(base + RVA_MAP_FIND);
    node_release = (node_release_fn)(base + RVA_NODE_RELEASE);
    op_delete = (op_delete_fn)(base + RVA_OP_DELETE);

    rel = (LONG)delta;
    if (!VirtualProtect(thunk + 1, 4, PAGE_EXECUTE_READWRITE, &old)) {
        log_line("VirtualProtect failed (%lu) on the append thunk", GetLastError());
        return 0;
    }
    *(LONG *)(thunk + 1) = rel;   /* patched before the engine runs (DllMain of a dependency) */
    VirtualProtect(thunk + 1, 4, old, &old);
    FlushInstructionCache(GetCurrentProcess(), thunk, 5);
    return 1;
}

/* Optional settings file next to Stonehearth.exe:
 *   [patch]
 *   coalesce_threshold=512   ; 0 turns coalescing off
 *   trace_stats=0            ; N > 0: log trace update statistics every N seconds
 *   disable=0                ; 1 = proxy only, no patches
 * The environment variables STONEHEARTH_COALESCE_THRESHOLD and
 * STONEHEARTH_PATCH_DISABLE override the file. */
static WCHAR ini_path[MAX_PATH];

static void init_ini_path(void)
{
    DWORD n = GetModuleFileNameW(NULL, ini_path, MAX_PATH);
    if (n == 0 || n >= MAX_PATH) { ini_path[0] = 0; return; }
    while (n > 0 && ini_path[n - 1] != L'\\') n--;
    ini_path[n] = 0;
    if (n + 24 >= MAX_PATH) { ini_path[0] = 0; return; }
    lstrcatW(ini_path, L"stonehearth_patch.ini");
}

static void read_coalesce_threshold(void)
{
    char v[16];
    DWORD n, i;
    LONG x = 0;
    if (!ini_path[0]) init_ini_path();
    if (ini_path[0]) {
        coalesce_threshold = (LONG)GetPrivateProfileIntW(L"patch", L"coalesce_threshold", coalesce_threshold, ini_path);
        trace_stats_seconds = (LONG)GetPrivateProfileIntW(L"patch", L"trace_stats", 0, ini_path);
    }
    n = GetEnvironmentVariableA("STONEHEARTH_COALESCE_THRESHOLD", v, sizeof(v));
    if (n == 0 || n >= sizeof(v)) return;
    for (i = 0; i < n && v[i] >= '0' && v[i] <= '9'; i++) x = x * 10 + (v[i] - '0');
    if (i == n) coalesce_threshold = x;
}

/* Test hook: run the queue coalescing on an array built by a test harness. */
__declspec(dllexport) int stonehearth_coalesce_test(void *array_internal, LONG threshold)
{
    return coalesce_queue(array_internal, threshold);
}

static int engine_matches(BYTE *base)
{
    IMAGE_DOS_HEADER *dos = (IMAGE_DOS_HEADER *)base;
    IMAGE_NT_HEADERS64 *nt;
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) {
        return 0;
    }
    nt = (IMAGE_NT_HEADERS64 *)(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) {
        return 0;
    }
    if (nt->FileHeader.TimeDateStamp != ENGINE_TIMESTAMP || nt->OptionalHeader.SizeOfImage != ENGINE_IMAGE_SIZE) {
        log_line("stonehearthd.dll is a different build (timestamp %08lx, size %08lx); expected %08lx/%08lx. "
                 "No patches applied.", nt->FileHeader.TimeDateStamp, nt->OptionalHeader.SizeOfImage,
                 ENGINE_TIMESTAMP, ENGINE_IMAGE_SIZE);
        return 0;
    }
    return 1;
}

static int apply_patches(HMODULE engine)
{
    BYTE *base = (BYTE *)engine;
    int i, j, applied = 0;

    if (!engine_matches(base)) {
        return 0;
    }
    /* check every site first: all or nothing */
    for (i = 0; i < COUNT(byte_patches); i++) {
        const BytePatch *p = &byte_patches[i];
        BYTE *at = base + p->rva;
        int is_orig = 1, is_new = 1;
        for (j = 0; j < p->len; j++) {
            if (at[j] != p->orig[j]) is_orig = 0;
            if (at[j] != p->repl[j]) is_new = 0;
        }
        if (!is_orig && !is_new) {
            log_line("patch site of '%s' at rva %06lx holds unexpected bytes. No patches applied.", p->name, p->rva);
            return 0;
        }
    }
    for (i = 0; i < COUNT(byte_patches); i++) {
        const BytePatch *p = &byte_patches[i];
        BYTE *at = base + p->rva;
        DWORD old;
        if (memcmp(at, p->repl, p->len) == 0) {
            log_line("already applied: %s", p->name);
            applied++;
            continue;
        }
        if (!VirtualProtect(at, p->len, PAGE_EXECUTE_READWRITE, &old)) {
            log_line("VirtualProtect failed (%lu) for '%s'", GetLastError(), p->name);
            continue;
        }
        for (j = 0; j < p->len; j++) {
            at[j] = p->repl[j];
        }
        VirtualProtect(at, p->len, old, &old);
        FlushInstructionCache(GetCurrentProcess(), at, p->len);
        log_line("applied: %s", p->name);
        applied++;
    }
    read_coalesce_threshold();
    if (coalesce_threshold <= 0) {
        log_line("coalesce_threshold=0: trace update coalescing off");
    } else if (install_append_hook(base)) {
        log_line("applied: coalesce superseded trace updates when the UI event queue has >= %ld events",
                 coalesce_threshold);
        applied++;
        if (trace_stats_seconds > 0) {
            log_line("trace stats every %ld s (diagnostics)", trace_stats_seconds);
        }
    }
    return applied;
}

static int patching_disabled(void)
{
    char v[8];
    DWORD n = GetEnvironmentVariableA("STONEHEARTH_PATCH_DISABLE", v, sizeof(v));
    if (n > 0 && n < sizeof(v)) return v[0] == '1';
    if (!ini_path[0]) init_ini_path();
    return ini_path[0] && GetPrivateProfileIntW(L"patch", L"disable", 0, ini_path) == 1;
}

static void try_patch(void)
{
    HMODULE engine = GetModuleHandleW(L"stonehearthd.dll");
    if (!engine) {
        return;
    }
    if (InterlockedCompareExchange(&patches_applied, 0, -1) != -1) {
        return;   /* done once already */
    }
    if (patching_disabled()) {
        log_line("patches disabled (STONEHEARTH_PATCH_DISABLE=1 or disable=1 in stonehearth_patch.ini): proxy only");
        return;
    }
    patches_applied = apply_patches(engine);
    log_line("%ld of %d patches active", patches_applied, COUNT(byte_patches) + 1);
}

/* Exported for tests: number of patches applied, -1 if not tried yet. */
__declspec(dllexport) LONG stonehearth_patch_status(void)
{
    try_patch();
    return patches_applied;
}

static int is_game_exe(void)
{
    WCHAR exe[MAX_PATH];
    DWORD n = GetModuleFileNameW(NULL, exe, MAX_PATH);
    const WCHAR *name = exe;
    DWORD i;
    if (n == 0 || n >= MAX_PATH) {
        return 0;
    }
    for (i = 0; i < n; i++) {
        if (exe[i] == L'\\') name = exe + i + 1;
    }
    return lstrcmpiW(name, L"Stonehearth.exe") == 0;
}

/* CEF starts its helper processes (renderer, GPU, utility) as
 * Stonehearth.exe --type=...; they load stonehearthd.dll too, but the engine
 * never runs there. */
static int is_cef_helper(void)
{
    static const WCHAR key[] = L"--type=";
    const WCHAR *c = GetCommandLineW();
    int i;
    for (; c && *c; c++) {
        for (i = 0; key[i] && c[i] == key[i]; i++) {
        }
        if (!key[i]) return 1;
    }
    return 0;
}

static void start_loading_window(void);

/* Fallback if the engine was not visible yet when this DLL loaded: retry
 * for 30 s from a thread (it starts after the loader lock is released). */
static DWORD WINAPI wait_for_engine(LPVOID arg)
{
    int i;
    (void)arg;
    for (i = 0; i < 300; i++) {
        if (GetModuleHandleW(L"stonehearthd.dll")) {
            init_log_path();
            log_line("stonehearth patch: engine appeared after %d ms", i * 100);
            try_patch();
            start_loading_window();
            return 0;
        }
        Sleep(100);
    }
    return 0;
}

/* ------------------------------------------------------------ loading window
 *
 * Optional (loading_window=1 in the ini): a small always-on-top window that
 * shows what the game is doing while it starts and while it loads a save,
 * before and under the "Radiant" splash, with a progress bar and memory use.
 * It only reads stonehearth.log (the phases below are log lines) and the
 * process memory counters; it changes nothing in the game. It never takes
 * focus; a click hides it until the next start or load. Phase times of the
 * last run are kept in the ini ([loading_times]) to estimate progress and
 * time left.
 */
typedef struct {
    const char *name;
    const char *markers[3];   /* any of these in a log line starts the phase */
} LoadPhase;

static const LoadPhase startup_phases[] = {
    { "Starting the engine",       { NULL } },
    { "Mounting mods",             { "| resources ", "Modules have been modified", NULL } },
    { "Starting the renderer",     { "Initializing OpenGL", "Initializing GL2 backend", NULL } },
    { "Starting the interface",    { "cef started", NULL } },
    { "Building the item catalog", { "stonehearth_ace.catalog", NULL } },
    { "Initializing mods",         { "Mod List:", "ACE server service initialized", "monkey-patching" } },
    { "Signing in",                { "Authenticating", NULL } },
    { "Starting the client",       { "Authenticated", NULL } },
};
static const char *startup_done[] = { "stopped buffering", NULL };

static const LoadPhase load_phases[] = {
    { "Preparing to load the save",  { NULL } },
    { "Reloading mods",              { "| resources ", NULL } },
    { "Loading the world",           { "load progress", NULL } },
    { "Rebuilding the item catalog", { "stonehearth_ace.catalog", NULL } },
    { "Initializing mods",           { "Mod List:", "ACE server service initialized", "monkey-patching" } },
    { "Starting the simulation",     { NULL } },   /* the first line after the mod init lines */
};
static const char *load_start[] = { "loading save \"", "Loading save:", NULL };
static const char *load_done[] = { "Finished Loading Simulation", "finished loading game", NULL };

#define SEQ_NONE 0
#define SEQ_STARTUP 1
#define SEQ_LOAD 2
#define MAX_PHASES 8

static struct {
    WCHAR log_file[MAX_PATH];
    int seq, phase, nphases, done, hidden_by_user, load_pct, saw_mod_init;
    ULONGLONG seq_start, phase_start, done_at;   /* ms, GetTickCount64 */
    LONG took[MAX_PHASES];                         /* ms per phase, this run */
    LONG expect[MAX_PHASES];                       /* ms per phase, last run */
    char last_msg[200];
    HWND hwnd;
    int offscreen;   /* tests: create the window off screen */
} lw;

static int line_has(const char *line, const char *const *markers)
{
    int i;
    for (i = 0; markers && markers[i]; i++) {
        if (strstr(line, markers[i])) return 1;
    }
    return 0;
}

static const LoadPhase *lw_phases(void)
{
    return lw.seq == SEQ_LOAD ? load_phases : startup_phases;
}

static void lw_load_expect(void)
{
    int i;
    WCHAR key[32];
    for (i = 0; i < lw.nphases; i++) {
        wsprintfW(key, L"%s_%d", lw.seq == SEQ_LOAD ? L"load" : L"startup", i);
        lw.expect[i] = ini_path[0] ? (LONG)GetPrivateProfileIntW(L"loading_times", key, 0, ini_path) : 0;
        lw.took[i] = 0;
    }
}

static void lw_save_took(void)
{
    int i;
    WCHAR key[32], val[16];
    if (!ini_path[0]) return;
    for (i = 0; i < lw.nphases; i++) {
        wsprintfW(key, L"%s_%d", lw.seq == SEQ_LOAD ? L"load" : L"startup", i);
        wsprintfW(val, L"%ld", lw.took[i]);
        WritePrivateProfileStringW(L"loading_times", key, val, ini_path);
    }
}

static void lw_begin(int seq, ULONGLONG start)
{
    lw.seq = seq;
    lw.nphases = seq == SEQ_LOAD ? (int)COUNT(load_phases) : (int)COUNT(startup_phases);
    lw.phase = 0;
    lw.done = 0;
    lw.hidden_by_user = 0;
    lw.load_pct = -1;
    lw.saw_mod_init = 0;
    lw.seq_start = lw.phase_start = start;
    lw_load_expect();
}

static void lw_advance(int phase, ULONGLONG now)
{
    if (phase <= lw.phase || phase >= lw.nphases) return;
    lw.took[lw.phase] = (LONG)(now - lw.phase_start);
    lw.phase = phase;
    lw.phase_start = now;
}

static void lw_finish(ULONGLONG now)
{
    lw.took[lw.phase] = (LONG)(now - lw.phase_start);
    lw.done = 1;
    lw.done_at = now;
    lw_save_took();
    log_line("loading window: %s took %lu s", lw.seq == SEQ_LOAD ? "save load" : "startup",
             (unsigned long)((now - lw.seq_start) / 1000));
}

static void lw_on_line(const char *line, ULONGLONG now)
{
    const LoadPhase *phases;
    const char *msg;
    int i, n;

    /* keep the message part (after "time | side | level | logger | ") */
    msg = line;
    for (i = 0, n = 0; line[i] && n < 4; i++) {
        if (line[i] == '|' ) { n++; msg = line + i + 1; }
    }
    while (*msg == ' ') msg++;
    lstrcpynA(lw.last_msg, msg, sizeof(lw.last_msg));

    if (line_has(line, load_start) && !(lw.seq == SEQ_LOAD && !lw.done)) {
        lw_begin(SEQ_LOAD, now);
        return;
    }
    if (lw.seq == SEQ_NONE || lw.done) return;
    if (line_has(line, lw.seq == SEQ_LOAD ? load_done : startup_done)) {
        lw_finish(now);
        return;
    }
    phases = lw_phases();
    if (lw.seq == SEQ_LOAD && lw.phase == 2) {
        const char *p = strstr(line, "%");
        if (p && strstr(line, "load progress")) {
            int v = 0, mul = 1;
            while (p > line && p[-1] >= '0' && p[-1] <= '9') { p--; v += (*p - '0') * mul; mul *= 10; }
            if (v >= 0 && v <= 100) lw.load_pct = v;
        }
    }
    if (lw.seq == SEQ_LOAD && lw.phase == 4) {
        if (strstr(line, "monkey-patching")) {
            lw.saw_mod_init = 1;
        } else if (lw.saw_mod_init) {
            lw_advance(5, now);
            return;
        }
    }
    for (i = lw.nphases - 1; i > lw.phase; i--) {
        if (line_has(line, phases[i].markers)) {
            lw_advance(i, now);
            break;
        }
    }
}

/* tail the log: read what was appended since last time */
static HANDLE lw_file = INVALID_HANDLE_VALUE;
static LONGLONG lw_offset;
static char lw_partial[1024];
static int lw_partial_len;

static void lw_poll_log(void)
{
    char buf[16384];
    DWORD got = 0, i;
    LARGE_INTEGER size;
    ULONGLONG now = GetTickCount64();

    if (lw_file == INVALID_HANDLE_VALUE) {
        lw_file = CreateFileW(lw.log_file, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                              NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        if (lw_file == INVALID_HANDLE_VALUE) return;
        lw_offset = 0;
        lw_partial_len = 0;
    }
    if (!GetFileSizeEx(lw_file, &size)) return;
    if (size.QuadPart < lw_offset) {   /* recreated by a new game start */
        lw_offset = 0;
        lw_partial_len = 0;
    }
    while (lw_offset < size.QuadPart) {
        LARGE_INTEGER pos;
        pos.QuadPart = lw_offset;
        if (!SetFilePointerEx(lw_file, pos, NULL, FILE_BEGIN)) return;
        if (!ReadFile(lw_file, buf, sizeof(buf), &got, NULL) || got == 0) return;
        lw_offset += got;
        for (i = 0; i < got; i++) {
            char c = buf[i];
            if (c == '\n' || c == '\r') {
                if (lw_partial_len > 0) {
                    lw_partial[lw_partial_len] = 0;
                    lw_on_line(lw_partial, now);
                    lw_partial_len = 0;
                }
            } else if (lw_partial_len < (int)sizeof(lw_partial) - 1) {
                lw_partial[lw_partial_len++] = c;
            }
        }
    }
}

static void lw_fmt_gb(char *out, unsigned long long bytes)
{
    unsigned long long tenths = bytes / (1024ull * 1024 * 1024 / 10);
    if (bytes < 1024ull * 1024 * 1024) {
        wsprintfA(out, "%lu MB", (unsigned long)(bytes / (1024 * 1024)));
        return;
    }
    wsprintfA(out, "%lu.%lu GB", (unsigned long)(tenths / 10), (unsigned long)(tenths % 10));
}

static void lw_fmt_time(char *out, ULONGLONG ms)
{
    unsigned long s = (unsigned long)(ms / 1000);
    wsprintfA(out, "%lu:%02lu", s / 60, s % 60);
}

typedef BOOL (WINAPI *get_pmi_fn)(HANDLE, void *, DWORD);

/* draws the window's content onto dc (double buffered) */
static void lw_draw(HDC dc, RECT rc)
{
    RECT bar;
    HDC mem;
    HBITMAP bmp, old_bmp;
    HFONT big, normal, small, old_font;
    HBRUSH b;
    char text[300], a[32], c[32], d[32], e[32];
    ULONGLONG now = GetTickCount64();
    ULONGLONG elapsed = lw.seq ? now - lw.seq_start : 0;
    LONGLONG expect_total = 0, expect_done = 0;
    int i, pct;
    MEMORYSTATUSEX ms;
    struct { DWORD cb, faults; SIZE_T peak_ws, ws, a1, a2, a3, a4, pagefile, peak_pagefile, priv; } pmi;
    static get_pmi_fn get_pmi;

    mem = CreateCompatibleDC(dc);
    bmp = CreateCompatibleBitmap(dc, rc.right, rc.bottom);
    old_bmp = (HBITMAP)SelectObject(mem, bmp);
    b = CreateSolidBrush(RGB(30, 31, 36));
    FillRect(mem, &rc, b);
    DeleteObject(b);
    SetBkMode(mem, TRANSPARENT);
    big = CreateFontA(20, 0, 0, 0, FW_BOLD, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, "Segoe UI");
    normal = CreateFontA(16, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, "Segoe UI");
    small = CreateFontA(13, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, "Segoe UI");

    /* progress: from last run's phase times if known, else by phase count */
    for (i = 0; i < lw.nphases; i++) {
        expect_total += lw.expect[i];
        if (i < lw.phase) expect_done += lw.expect[i];
    }
    if (lw.done) {
        pct = 100;
    } else if (expect_total > 0) {
        LONGLONG in_phase = (LONGLONG)(now - lw.phase_start);
        if (in_phase > lw.expect[lw.phase]) in_phase = lw.expect[lw.phase];
        pct = (int)(100 * (expect_done + in_phase) / expect_total);
    } else {
        pct = lw.nphases ? 100 * lw.phase / lw.nphases : 0;
        if (lw.seq == SEQ_LOAD && lw.phase == 2 && lw.load_pct >= 0) pct += lw.load_pct / lw.nphases;
    }
    if (pct > 99 && !lw.done) pct = 99;

    old_font = (HFONT)SelectObject(mem, big);
    SetTextColor(mem, RGB(240, 240, 240));
    wsprintfA(text, "Stonehearth is %s", lw.seq == SEQ_LOAD ? "loading a save" : "starting");
    TextOutA(mem, 16, 10, text, lstrlenA(text));

    /* a click hides the window until the next load (lw_begin resets hidden_by_user) */
    SelectObject(mem, small);
    SetTextColor(mem, RGB(150, 150, 158));
    {
        RECT r1;
        r1.left = 16; r1.top = 15; r1.right = rc.right - 12; r1.bottom = 34;
        DrawTextA(mem, "click to hide", -1, &r1, DT_RIGHT | DT_SINGLELINE | DT_NOPREFIX);
    }
    SetTextColor(mem, RGB(240, 240, 240));

    SelectObject(mem, normal);
    if (lw.done) {
        wsprintfA(text, "Done");
    } else if (lw.seq == SEQ_LOAD && lw.phase == 2 && lw.load_pct >= 0) {
        wsprintfA(text, "%s %d%%  (step %d of %d)", lw_phases()[lw.phase].name, lw.load_pct, lw.phase + 1, lw.nphases);
    } else {
        wsprintfA(text, "%s  (step %d of %d)", lw_phases()[lw.phase].name, lw.phase + 1, lw.nphases);
    }
    TextOutA(mem, 16, 38, text, lstrlenA(text));

    bar.left = 16; bar.top = 62; bar.right = rc.right - 16; bar.bottom = 80;
    b = CreateSolidBrush(RGB(60, 62, 70));
    FillRect(mem, &bar, b);
    DeleteObject(b);
    bar.right = bar.left + (bar.right - bar.left) * pct / 100;
    b = CreateSolidBrush(RGB(96, 168, 96));
    FillRect(mem, &bar, b);
    DeleteObject(b);

    lw_fmt_time(a, elapsed);
    if (expect_total > 0 && !lw.done && (LONGLONG)elapsed < expect_total) {
        lw_fmt_time(c, (ULONGLONG)(expect_total - (LONGLONG)elapsed));
        wsprintfA(text, "%d%% overall   %s elapsed, about %s left (from the last run)", pct, a, c);
    } else {
        wsprintfA(text, "%d%% overall   %s elapsed", pct, a);
    }
    TextOutA(mem, 16, 86, text, lstrlenA(text));

    if (!get_pmi) get_pmi = (get_pmi_fn)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "K32GetProcessMemoryInfo");
    ms.dwLength = sizeof(ms);
    if (get_pmi && GlobalMemoryStatusEx(&ms)) {
        ZeroMemory(&pmi, sizeof(pmi));
        pmi.cb = sizeof(pmi);
        if (get_pmi(GetCurrentProcess(), &pmi, sizeof(pmi))) {
            lw_fmt_gb(a, pmi.priv);
            lw_fmt_gb(c, pmi.ws);
            lw_fmt_gb(d, ms.ullAvailPhys);
            lw_fmt_gb(e, ms.ullTotalPhys);
            wsprintfA(text, "Game memory %s (%s in RAM)   System: %s free of %s", a, c, d, e);
            TextOutA(mem, 16, 108, text, lstrlenA(text));
        }
    }

    SelectObject(mem, small);
    SetTextColor(mem, RGB(150, 150, 158));
    {
        RECT r2;
        r2.left = 16; r2.top = 132; r2.right = rc.right - 16; r2.bottom = rc.bottom - 4;
        DrawTextA(mem, lw.last_msg, -1, &r2, DT_LEFT | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX);
    }

    BitBlt(dc, 0, 0, rc.right, rc.bottom, mem, 0, 0, SRCCOPY);
    SelectObject(mem, old_font);
    SelectObject(mem, old_bmp);
    DeleteObject(bmp);
    DeleteDC(mem);
    DeleteObject(big);
    DeleteObject(normal);
    DeleteObject(small);
}

static void lw_paint(HWND hwnd)
{
    PAINTSTRUCT ps;
    RECT rc;
    HDC dc = BeginPaint(hwnd, &ps);
    GetClientRect(hwnd, &rc);
    lw_draw(dc, rc);
    EndPaint(hwnd, &ps);
}

/* Test hooks: the window's state, and its content rendered to a .bmp file
 * (no screen capture). state: seq, phase, done, visible, hidden_by_user, load_pct */
__declspec(dllexport) void stonehearth_loading_window_state(int *out)
{
    out[0] = lw.seq;
    out[1] = lw.phase;
    out[2] = lw.done;
    out[3] = lw.hwnd ? IsWindowVisible(lw.hwnd) : 0;
    out[4] = lw.hidden_by_user;
    out[5] = lw.load_pct;
}

__declspec(dllexport) int stonehearth_loading_window_snapshot(const WCHAR *bmp_path)
{
    RECT rc;
    HDC screen, mem;
    HBITMAP bmp, old;
    BITMAPINFOHEADER bi;
    BITMAPFILEHEADER bf;
    DWORD size, written;
    void *bits;
    HANDLE f;
    int ok = 0;
    if (!lw.hwnd || !GetClientRect(lw.hwnd, &rc)) return 0;
    screen = GetDC(NULL);
    mem = CreateCompatibleDC(screen);
    ZeroMemory(&bi, sizeof(bi));
    bi.biSize = sizeof(bi);
    bi.biWidth = rc.right;
    bi.biHeight = rc.bottom;
    bi.biPlanes = 1;
    bi.biBitCount = 32;
    bmp = CreateDIBSection(screen, (BITMAPINFO *)&bi, DIB_RGB_COLORS, &bits, NULL, 0);
    if (bmp && mem) {
        old = (HBITMAP)SelectObject(mem, bmp);
        lw_draw(mem, rc);
        GdiFlush();
        size = (DWORD)(rc.right * rc.bottom * 4);
        ZeroMemory(&bf, sizeof(bf));
        bf.bfType = 0x4D42;
        bf.bfOffBits = sizeof(bf) + sizeof(bi);
        bf.bfSize = bf.bfOffBits + size;
        f = CreateFileW(bmp_path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (f != INVALID_HANDLE_VALUE) {
            WriteFile(f, &bf, sizeof(bf), &written, NULL);
            WriteFile(f, &bi, sizeof(bi), &written, NULL);
            WriteFile(f, bits, size, &written, NULL);
            CloseHandle(f);
            ok = 1;
        }
        SelectObject(mem, old);
        DeleteObject(bmp);
    }
    if (mem) DeleteDC(mem);
    ReleaseDC(NULL, screen);
    return ok;
}

static LRESULT CALLBACK lw_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    switch (msg) {
    case WM_TIMER: {
        ULONGLONG now = GetTickCount64();
        int show;
        lw_poll_log();
        show = lw.seq != SEQ_NONE && !lw.hidden_by_user && !(lw.done && now - lw.done_at > 2000);
        if (show && !IsWindowVisible(hwnd)) ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        if (!show && IsWindowVisible(hwnd)) ShowWindow(hwnd, SW_HIDE);
        if (show) InvalidateRect(hwnd, NULL, FALSE);
        return 0;
    }
    case WM_PAINT:
        lw_paint(hwnd);
        return 0;
    case WM_ERASEBKGND:
        return 1;
    case WM_LBUTTONDOWN:
        lw.hidden_by_user = 1;
        ShowWindow(hwnd, SW_HIDE);
        return 0;
    case WM_MOUSEACTIVATE:
        return MA_NOACTIVATE;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/* stonehearth.log: the game root (parent of x64), the exe folder, or the
 * current directory; the first one that appears */
static int lw_find_log(void)
{
    WCHAR exe[MAX_PATH], cand[3][MAX_PATH];
    DWORD n = GetModuleFileNameW(NULL, exe, MAX_PATH);
    int i, k;
    if (n == 0 || n >= MAX_PATH) return 0;
    while (n > 0 && exe[n - 1] != L'\\') n--;
    exe[n] = 0;                                   /* ...\x64\ */
    lstrcpyW(cand[1], exe);
    k = (int)n - 1;
    while (k > 0 && exe[k - 1] != L'\\') k--;
    lstrcpynW(cand[0], exe, k + 1);               /* game root */
    GetCurrentDirectoryW(MAX_PATH - 20, cand[2]);
    lstrcatW(cand[2], L"\\");
    for (i = 0; i < 3; i++) {
        if (lstrlenW(cand[i]) + 20 >= MAX_PATH) continue;
        lstrcatW(cand[i], L"stonehearth.log");
        if (GetFileAttributesW(cand[i]) != INVALID_FILE_ATTRIBUTES) {
            lstrcpyW(lw.log_file, cand[i]);
            return 1;
        }
    }
    return 0;
}

static DWORD WINAPI lw_thread(LPVOID arg)
{
    WNDCLASSW wc;
    MSG m;
    int i, w = 560, h = 156;
    FILETIME created, x1, x2, x3, nowft;
    ULONGLONG since_start_ms = 0;

    if (arg) {
        lstrcpynW(lw.log_file, (const WCHAR *)arg, MAX_PATH);
    } else {
        for (i = 0; i < 600 && !lw_find_log(); i++) Sleep(100);   /* up to 60 s */
        if (!lw.log_file[0]) {
            log_line("loading window: stonehearth.log not found, no window");
            return 0;
        }
    }
    log_line("loading window: following %S", lw.log_file);

    /* the startup sequence counts from process start */
    if (GetProcessTimes(GetCurrentProcess(), &created, &x1, &x2, &x3)) {
        ULARGE_INTEGER a, b;
        GetSystemTimeAsFileTime(&nowft);
        a.LowPart = created.dwLowDateTime; a.HighPart = created.dwHighDateTime;
        b.LowPart = nowft.dwLowDateTime; b.HighPart = nowft.dwHighDateTime;
        if (b.QuadPart > a.QuadPart) since_start_ms = (b.QuadPart - a.QuadPart) / 10000;
    }
    lw_begin(SEQ_STARTUP, GetTickCount64() - since_start_ms);

    ZeroMemory(&wc, sizeof(wc));
    wc.lpfnWndProc = lw_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hCursor = LoadCursorW(NULL, (LPCWSTR)IDC_ARROW);
    wc.lpszClassName = L"StonehearthPatchLoadingWindow";
    RegisterClassW(&wc);
    lw.hwnd = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, wc.lpszClassName,
                              L"Stonehearth loading", WS_POPUP | WS_BORDER,
                              lw.offscreen ? -32000 : (GetSystemMetrics(SM_CXSCREEN) - w) / 2,
                              lw.offscreen ? -32000 : GetSystemMetrics(SM_CYSCREEN) - h - 90,
                              w, h, NULL, NULL, wc.hInstance, NULL);
    if (!lw.hwnd) {
        log_line("loading window: CreateWindowEx failed (%lu)", GetLastError());
        return 0;
    }
    SetTimer(lw.hwnd, 1, 250, NULL);
    while (GetMessageW(&m, NULL, 0, 0) > 0) {
        TranslateMessage(&m);
        DispatchMessageW(&m);
    }
    return 0;
}

static void start_loading_window(void)
{
    HANDLE t;
    if (!ini_path[0]) init_ini_path();
    if (!ini_path[0] || GetPrivateProfileIntW(L"patch", L"loading_window", 0, ini_path) != 1) return;
    t = CreateThread(NULL, 0, lw_thread, NULL, 0, NULL);
    if (t) CloseHandle(t);
}

/* Test hook: run the loading window on a given log file. */
__declspec(dllexport) void stonehearth_loading_window_test(const WCHAR *log_file, int offscreen)
{
    static WCHAR path[MAX_PATH];
    HANDLE t;
    if (!ini_path[0]) init_ini_path();
    if (!log_path[0]) init_log_path();
    lstrcpynW(path, log_file, MAX_PATH);
    lw.offscreen = offscreen;
    t = CreateThread(NULL, 0, lw_thread, path, 0, NULL);
    if (t) CloseHandle(t);
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(instance);
        load_real_version();
        /* Patch only the game process. CEF helper processes are also
         * Stonehearth.exe and load stonehearthd.dll, but just get the proxy. */
        if (is_cef_helper()) {
            if (GetModuleHandleW(L"stonehearthd.dll")) {
                init_log_path();
                log_line("CEF helper process (--type=...): proxy only, no patches");
            }
        } else if (GetModuleHandleW(L"stonehearthd.dll")) {
            init_log_path();
            log_line("stonehearth patch loaded (proxy version.dll, real one %s)",
                     real_version ? "loaded" : "MISSING");
            try_patch();
            start_loading_window();
        } else if (is_game_exe()) {
            HANDLE t = CreateThread(NULL, 0, wait_for_engine, NULL, 0, NULL);
            if (t) CloseHandle(t);
        }
    }
    return TRUE;
}
