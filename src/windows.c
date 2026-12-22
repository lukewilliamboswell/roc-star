// Windows services used by the native runner. Built against Zig's bundled
// MinGW-w64 UCRT headers with -fms-extensions (for __try/__except and SanCov
// section placement), matching libFuzzer and SQLite.
#define _CRT_RAND_S
#define _CRT_SECURE_NO_WARNINGS
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <signal.h>
#include <string.h>
#include <errno.h>
#include <io.h>
#include <fcntl.h>
#include <direct.h>

// LLVM emits .SCOV$CM and .SCOVP$M and passes start + 8 to the callbacks.
// Link the sentinels even for uninstrumented applications (empty ranges).
#pragma section(".SCOV$CA", read, write)
#pragma section(".SCOV$CZ", read, write)
#pragma section(".SCOVP$A", read)
#pragma section(".SCOVP$Z", read)
__declspec(allocate(".SCOV$CA")) unsigned __int64 __start___sancov_cntrs = 0;
__declspec(allocate(".SCOV$CZ")) unsigned char __stop___sancov_cntrs = 0;
__declspec(allocate(".SCOVP$A")) const unsigned __int64 __start___sancov_pcs = 0;
__declspec(allocate(".SCOVP$Z")) const unsigned __int64 __stop___sancov_pcs = 0;
__declspec(thread) size_t __sancov_lowest_stack;

// The C runtime starts with text-mode output, which turns every LF into CR LF.
// Output is the same bytes on every system, so that a target's name read from
// --list-targets is one that --target accepts.
__attribute__((constructor)) static void star_binary_output(void) {
    (void)_setmode(1, _O_BINARY);
    (void)_setmode(2, _O_BINARY);
}

// An application manifest that makes UTF-8 the process's ANSI code page. The
// host is UTF-8 throughout, and libFuzzer opens files and lists corpora with
// the ANSI calls: without this a path with a letter outside ASCII, such as a
// user name, reaches the two in different encodings and the engine refuses to
// start. The linker takes a program's resources from its .rsrc section; this
// is a directory with one entry at each level: RT_MANIFEST, 1, language neutral.
__asm__(
    ".section .rsrc,\"dr\"\n"
    ".balign 4\n"
    "star_resources:\n"
    ".long 0, 0, 0, 0x10000, 24, 0x80000000 + star_manifest_names - star_resources\n"
    "star_manifest_names:\n"
    ".long 0, 0, 0, 0x10000, 1, 0x80000000 + star_manifest_languages - star_resources\n"
    "star_manifest_languages:\n"
    ".long 0, 0, 0, 0x10000, 0, star_manifest_entry - star_resources\n"
    "star_manifest_entry:\n"
    ".rva star_manifest\n"
    ".long star_manifest_end - star_manifest, 0, 0\n"
    "star_manifest:\n"
    ".ascii \""
    "<assembly xmlns='urn:schemas-microsoft-com:asm.v1' manifestVersion='1.0'>"
    "<trustInfo xmlns='urn:schemas-microsoft-com:asm.v3'><security><requestedPrivileges>"
    "<requestedExecutionLevel level='asInvoker' uiAccess='false'/>"
    "</requestedPrivileges></security></trustInfo>"
    "<application xmlns='urn:schemas-microsoft-com:asm.v3'><windowsSettings>"
    "<activeCodePage xmlns='http://schemas.microsoft.com/SMI/2019/WindowsSettings'>UTF-8</activeCodePage>"
    "</windowsSettings></application></assembly>\"\n"
    "star_manifest_end:\n"
    ".balign 4\n"
    ".text\n");

static wchar_t *utf8_to_wide(const char *s) {
    if (!s) return NULL;
    int need = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (need <= 0) need = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (need <= 0) return NULL;
    wchar_t *buf = (wchar_t *)malloc((size_t)need * sizeof(wchar_t));
    if (!buf) return NULL;
    if (MultiByteToWideChar(CP_UTF8, 0, s, -1, buf, need) <= 0) {
        free(buf);
        return NULL;
    }
    return buf;
}

static char *wide_to_utf8(const wchar_t *w) {
    if (!w) return NULL;
    int need = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    if (need <= 0) return NULL;
    char *buf = (char *)malloc((size_t)need);
    if (!buf) return NULL;
    if (WideCharToMultiByte(CP_UTF8, 0, w, -1, buf, need, NULL, NULL) <= 0) {
        free(buf);
        return NULL;
    }
    return buf;
}

static void fast_abort(int sig) {
    (void)sig;
    TerminateProcess(GetCurrentProcess(), 0xC0000409u);
}

void star_fast_crash(void) {
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
    _set_abort_behavior(0, _WRITE_ABORT_MSG | _CALL_REPORTFAULT);
    signal(SIGABRT, fast_abort);
}

void star_utf8_argv(int *argc, char ***argv) {
    star_fast_crash();
    SetConsoleOutputCP(CP_UTF8);
    int wargc = 0;
    LPWSTR *wargv = CommandLineToArgvW(GetCommandLineW(), &wargc);
    if (!wargv || wargc <= 0) return;
    char **uargv = (char **)malloc(((size_t)wargc + 1) * sizeof(char *));
    if (!uargv) {
        LocalFree(wargv);
        return;
    }
    for (int i = 0; i < wargc; ++i) {
        uargv[i] = wide_to_utf8(wargv[i]);
        if (!uargv[i]) {
            for (int j = 0; j < i; ++j) free(uargv[j]);
            free(uargv);
            LocalFree(wargv);
            return;
        }
    }
    uargv[wargc] = NULL;
    LocalFree(wargv);
    *argc = wargc;
    *argv = uargv;
}

FILE *star_fopen(const char *path, const char *mode) {
    wchar_t *wpath = utf8_to_wide(path);
    wchar_t *wmode = utf8_to_wide(mode);
    FILE *f = (wpath && wmode) ? _wfopen(wpath, wmode) : NULL;
    free(wpath);
    free(wmode);
    return f;
}

int star_unlink(const char *path) {
    wchar_t *wpath = utf8_to_wide(path);
    if (!wpath) return -1;
    int rc = _wunlink(wpath);
    free(wpath);
    return rc;
}

int star_temp_dir(char *buf, size_t cap) {
    if (!buf || cap < 2) return -1;
    wchar_t wbuf[MAX_PATH + 2];
    DWORD n = GetTempPathW(MAX_PATH + 1, wbuf);
    if (n == 0 || n > MAX_PATH) return -1;
    while (n > 1 && (wbuf[n - 1] == L'\\' || wbuf[n - 1] == L'/')) wbuf[--n] = L'\0';
    int need = WideCharToMultiByte(CP_UTF8, 0, wbuf, -1, NULL, 0, NULL, NULL);
    if (need <= 0 || (size_t)need > cap) return -1;
    return WideCharToMultiByte(CP_UTF8, 0, wbuf, -1, buf, (int)cap, NULL, NULL) > 0 ? need - 1 : -1;
}

int setenv(const char *key, const char *value, int overwrite) {
    wchar_t *wkey = utf8_to_wide(key);
    if (!wkey) return -1;
    if (!overwrite && _wgetenv(wkey)) {
        free(wkey);
        return 0;
    }
    wchar_t *wval = utf8_to_wide(value);
    if (!wval) {
        free(wkey);
        return -1;
    }
    int rc = _wputenv_s(wkey, wval);
    free(wkey);
    free(wval);
    return rc;
}

char *mkdtemp(char *path) {
    size_t len = strlen(path);
    if (len < 6) return NULL;
    // The final mkdir is exclusive even when multiple workers race.
    for (int tries = 0; tries < 64; ++tries) {
        unsigned int n;
        if (rand_s(&n)) return NULL;
        sprintf_s(path + len - 6, 7, "%06x", n & 0xffffff);
        wchar_t *wpath = utf8_to_wide(path);
        if (!wpath) return NULL;
        int rc = _wmkdir(wpath);
        int err = errno;
        free(wpath);
        if (rc == 0) return path;
        if (err != EEXIST) return NULL;
    }
    return NULL;
}

int star_replace(const char *src, const char *dest) {
    wchar_t *wsrc = utf8_to_wide(src);
    wchar_t *wdest = utf8_to_wide(dest);
    BOOL ok = (wsrc && wdest) ? MoveFileExW(wsrc, wdest, MOVEFILE_REPLACE_EXISTING) : FALSE;
    free(wsrc);
    free(wdest);
    return ok ? 0 : -1;
}

int star_same_file(const char *a, const char *b) {
    BY_HANDLE_FILE_INFORMATION info[2];
    for (int i = 0; i < 2; ++i) {
        wchar_t *wpath = utf8_to_wide(i ? b : a);
        if (!wpath) return -1;
        HANDLE h = CreateFileW(wpath, 0, FILE_SHARE_READ | FILE_SHARE_WRITE |
            FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        DWORD err = GetLastError();
        free(wpath);
        if (h == INVALID_HANDLE_VALUE) {
            return i && (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 0 : -1;
        }
        BOOL ok = GetFileInformationByHandle(h, &info[i]);
        CloseHandle(h);
        if (!ok) return -1;
    }
    return info[0].dwVolumeSerialNumber == info[1].dwVolumeSerialNumber &&
           info[0].nFileIndexHigh == info[1].nFileIndexHigh &&
           info[0].nFileIndexLow == info[1].nFileIndexLow;
}

void *star_map(int fd, size_t size) {
    HANDLE mapping = CreateFileMappingW((HANDLE)_get_osfhandle(fd), NULL,
        PAGE_READWRITE, 0, (DWORD)size, NULL);
    if (!mapping) return NULL;
    void *view = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, size);
    CloseHandle(mapping);
    return view;
}

void star_unmap(void *ptr) { UnmapViewOfFile(ptr); }

// A separate open file description keeps the child's log position intact.
intptr_t star_pread(int fd, void *buf, size_t len, __int64 offset) {
    HANDLE file = ReOpenFile((HANDLE)_get_osfhandle(fd), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0);
    if (file == INVALID_HANDLE_VALUE) return -1;
    LARGE_INTEGER pos;
    pos.QuadPart = offset;
    DWORD got;
    BOOL ok = SetFilePointerEx(file, pos, NULL, FILE_BEGIN) &&
              ReadFile(file, buf, (DWORD)len, &got, NULL);
    CloseHandle(file);
    return ok ? (intptr_t)got : -1;
}

int star_attach(void) {
    int channel = _dup(1);
    if (channel < 0 || _setmode(channel, _O_BINARY) < 0 ||
        !SetHandleInformation((HANDLE)_get_osfhandle(channel), HANDLE_FLAG_INHERIT, 0) ||
        _dup2(2, 1) != 0) return -1;
    return channel;
}

HANDLE star_job_limited(
    HANDLE child,
    unsigned __int64 max_job_bytes,
    unsigned int max_active_processes
) {
    HANDLE job = CreateJobObjectW(NULL, NULL);
    if (!job) return NULL;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    DWORD flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (max_job_bytes > 0) {
        flags |= JOB_OBJECT_LIMIT_JOB_MEMORY;
        limits.JobMemoryLimit = (SIZE_T)max_job_bytes;
    }
    if (max_active_processes > 0) {
        flags |= JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
        limits.BasicLimitInformation.ActiveProcessLimit = max_active_processes;
    }
    limits.BasicLimitInformation.LimitFlags = flags;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) ||
        !AssignProcessToJobObject(job, child)) {
        CloseHandle(job);
        return NULL;
    }
    return job;
}

HANDLE star_job(HANDLE child) {
    return star_job_limited(child, 0, 0);
}

// -2 means no bytes available yet, 0 means end of stream.
int star_read_pipe(HANDLE pipe, void *buf, unsigned int len) {
    DWORD ready, got;
    if (!PeekNamedPipe(pipe, NULL, 0, NULL, &ready, NULL))
        return GetLastError() == ERROR_BROKEN_PIPE ? 0 : -1;
    if (!ready) return -2;
    return ReadFile(pipe, buf, min(ready, len), &got, NULL) ? (int)got : -1;
}

unsigned __int64 star_memory(void) {
    MEMORYSTATUSEX memory = {sizeof(memory)};
    return GlobalMemoryStatusEx(&memory) ? memory.ullTotalPhys : 0;
}

static void (*interrupt_callback)(void);
static BOOL WINAPI interrupt_handler(DWORD event) {
    if (event != CTRL_C_EVENT && event != CTRL_BREAK_EVENT) return FALSE;
    interrupt_callback();
    return TRUE;
}

void star_interrupt(void (*callback)(void)) {
    interrupt_callback = callback;
    SetConsoleCtrlHandler(interrupt_handler, TRUE);
}

// Walk x64 unwind records while the sampled thread is paused. Never allocate
// or print in this path. The boundary is the host's call into Roc.
static size_t entry_start, entry_end;
void star_entry(size_t lo, size_t hi) {
    entry_start = lo;
    entry_end = hi;
}

static size_t walk(CONTEXT *ctx, size_t boundary, size_t *out, size_t cap, int *complete) {
    size_t n = 0;
    *complete = 0;
    // Sampling may interrupt a prologue or epilogue without valid unwind
    // metadata. Reject the incomplete walk without faulting the target.
    __try {
    while (ctx->Rip && ctx->Rsp < boundary && n < cap) {
        if (ctx->Rip >= entry_start && ctx->Rip < entry_end) {
            *complete = 1;
            break;
        }
        DWORD64 prev = ctx->Rsp, base;
        PRUNTIME_FUNCTION fn = RtlLookupFunctionEntry(ctx->Rip, &base, NULL);
        if (fn) {
            PVOID data;
            DWORD64 frame;
            RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, ctx->Rip, fn, ctx, &data, &frame, NULL);
        } else {
            // A leaf with no unwind metadata has its return PC at RSP.
            ctx->Rip = *(DWORD64 *)ctx->Rsp;
            ctx->Rsp += 8;
        }
        if (ctx->Rsp <= prev) break;
        if (ctx->Rsp >= boundary) {
            *complete = 1;
            break;
        }
        // Some Roc functions have no .pdata even when they reserve stack.
        // Never interpret an arbitrary stack value as a return address.
        MEMORY_BASIC_INFORMATION region;
        if (!ctx->Rip || !VirtualQuery((void *)ctx->Rip, &region, sizeof(region)) ||
            region.State != MEM_COMMIT || !(region.Protect & (PAGE_EXECUTE |
            PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY))) break;
        out[n++] = ctx->Rip;
    }
    } __except (GetExceptionCode() == EXCEPTION_ACCESS_VIOLATION ?
                 EXCEPTION_EXECUTE_HANDLER : EXCEPTION_CONTINUE_SEARCH) {
        *complete = 0;
    }
    return n;
}

int star_function(size_t pc, size_t *bounds) {
    DWORD64 base;
    PRUNTIME_FUNCTION fn = RtlLookupFunctionEntry(pc, &base, NULL);
    if (!fn) return 0;
    bounds[0] = base + fn->BeginAddress;
    bounds[1] = base + fn->EndAddress;
    return 1;
}

size_t star_alloc_stack(size_t boundary, size_t *out, size_t cap, int *complete) {
    CONTEXT ctx;
    RtlCaptureContext(&ctx);
    return walk(&ctx, boundary, out, cap, complete);
}

typedef void (*Sample)(size_t, size_t, size_t *, size_t, int);
static struct {
    HANDLE thread, stop, target, timer;
    Sample sample;
    volatile const unsigned char *inside;
    const size_t *boundary;
    unsigned interval_us;
} ticker;

static DWORD WINAPI sample_thread(void *unused) {
    (void)unused;
    HANDLE events[] = {ticker.stop, ticker.timer};
    LARGE_INTEGER interval;
    interval.QuadPart = -(LONGLONG)ticker.interval_us * 10;
    while (SetWaitableTimer(ticker.timer, &interval, 0, NULL, NULL, FALSE) &&
           WaitForMultipleObjects(2, events, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
        CONTEXT ctx;
        size_t pc = 0, bytes = 0, frames[1024], n = 0;
        int complete = 0;
        if (SuspendThread(ticker.target) == (DWORD)-1) break;
        ctx.ContextFlags = CONTEXT_FULL;
        if (GetThreadContext(ticker.target, &ctx) && *ticker.inside &&
            ctx.Rsp < *ticker.boundary) {
            pc = ctx.Rip;
            bytes = *ticker.boundary - ctx.Rsp;
            n = walk(&ctx, *ticker.boundary, frames, 1024, &complete);
        }
        ResumeThread(ticker.target);
        ticker.sample(pc, bytes, frames, n, complete);
    }
    return 0;
}

void star_stop_sampler(void) {
    if (ticker.thread) {
        SetEvent(ticker.stop);
        WaitForSingleObject(ticker.thread, INFINITE);
        CloseHandle(ticker.thread);
    }
    if (ticker.stop) CloseHandle(ticker.stop);
    if (ticker.target) CloseHandle(ticker.target);
    if (ticker.timer) CloseHandle(ticker.timer);
    ZeroMemory(&ticker, sizeof(ticker));
}

int star_start_sampler(unsigned us, Sample sample, const unsigned char *inside, const size_t *boundary) {
    ticker.sample = sample;
    ticker.inside = inside;
    ticker.boundary = boundary;
    ticker.interval_us = us;
    ticker.stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    ticker.timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    if (!ticker.timer) ticker.timer = CreateWaitableTimerW(NULL, FALSE, NULL);
    if (ticker.stop && ticker.timer && DuplicateHandle(GetCurrentProcess(), GetCurrentThread(),
        GetCurrentProcess(), &ticker.target, 0, FALSE, DUPLICATE_SAME_ACCESS))
        ticker.thread = CreateThread(NULL, 0, sample_thread, NULL, 0, NULL);
    if (!ticker.thread) star_stop_sampler();
    return ticker.thread != NULL;
}

#include <psapi.h>
size_t star_rss(HANDLE process) {
    PROCESS_MEMORY_COUNTERS counters;
    return GetProcessMemoryInfo(process, &counters, sizeof(counters)) ? counters.WorkingSetSize : 0;
}

// The HTTP parser, origin checks, access token and deadlines are shared
// with the Unix server. Only the loopback socket operations differ.
SOCKET star_listen(unsigned short port) {
    static int initialized;
    if (!initialized) {
        WSADATA data;
        if (WSAStartup(MAKEWORD(2, 2), &data)) return INVALID_SOCKET;
        initialized = 1;
    }
    SOCKET fd = WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_NO_HANDLE_INHERIT);
    if (fd == INVALID_SOCKET) return fd;
    BOOL exclusive = TRUE;
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (setsockopt(fd, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (char *)&exclusive, sizeof(exclusive)) ||
        bind(fd, (struct sockaddr *)&addr, sizeof(addr)) || listen(fd, 64)) {
        closesocket(fd);
        return INVALID_SOCKET;
    }
    return fd;
}

SOCKET star_accept(SOCKET listener) {
    SOCKET fd = accept(listener, NULL, NULL);
    if (fd != INVALID_SOCKET) {
        DWORD timeout = 5000;
        SetHandleInformation((HANDLE)fd, HANDLE_FLAG_INHERIT, 0);
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, (char *)&timeout, sizeof(timeout));
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, (char *)&timeout, sizeof(timeout));
    }
    return fd;
}

int star_browser(const char *url) {
    wchar_t *wurl = utf8_to_wide(url);
    if (!wurl) return 0;
    INT_PTR rc = (INT_PTR)ShellExecuteW(NULL, L"open", wurl, NULL, NULL, SW_SHOWNORMAL);
    free(wurl);
    return rc > 32;
}
