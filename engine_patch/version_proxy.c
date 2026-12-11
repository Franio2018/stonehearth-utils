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
    return applied;
}

static int patching_disabled(void)
{
    char v[8];
    DWORD n = GetEnvironmentVariableA("STONEHEARTH_PATCH_DISABLE", v, sizeof(v));
    return n > 0 && n < sizeof(v) && v[0] == '1';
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
        log_line("STONEHEARTH_PATCH_DISABLE=1: proxy only, no patches");
        return;
    }
    patches_applied = apply_patches(engine);
    log_line("%ld of %d patches active", patches_applied, COUNT(byte_patches));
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
            return 0;
        }
        Sleep(100);
    }
    return 0;
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(instance);
        load_real_version();
        /* Only the game process loads stonehearthd.dll; CEF helper processes
         * that pick up this DLL just get the proxy. */
        if (GetModuleHandleW(L"stonehearthd.dll")) {
            init_log_path();
            log_line("stonehearth patch loaded (proxy version.dll, real one %s)",
                     real_version ? "loaded" : "MISSING");
            try_patch();
        } else if (is_game_exe()) {
            HANDLE t = CreateThread(NULL, 0, wait_for_engine, NULL, 0, NULL);
            if (t) CloseHandle(t);
        }
    }
    return TRUE;
}
