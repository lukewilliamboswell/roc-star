/* The host of the programs in `tests/native/source_files`: it only calls.
 *
 * `src/perf/symbols.zig` tests how the debug information of these executables
 * reads. An application and its platform there have files, functions and lines
 * of the same names. To build them again, compile this file with
 * `zig cc -O1 -g0 -target TRIPLE -c host.c -o TARGET/host.o` in this folder, then
 * in the folder of `main.roc` run
 * `roc build --target=TARGET MODE main.roc --output=NAME`:
 *
 *   NAME                 TARGET    TRIPLE              MODE
 *   paths-checksums.elf  x64musl   x86_64-linux-musl   --opt=speed --debug
 *   paths-checksums.exe  x64mingw  x86_64-windows-gnu  --opt=speed --debug
 *   paths.macho          arm64mac  aarch64-macos       --opt=speed --debug
 *   paths-dev.elf        x64musl   x86_64-linux-musl   --opt=dev
 *   modules.elf          x64musl   x86_64-linux-musl   --opt=speed --debug
 *
 * `modules.elf` is of Roc 0.1.0, whose debug information names modules; the
 * others are of a compiler that names files (roc-lang/roc#13155).
 */
typedef unsigned long long U64;
extern U64 roc_star_run(U64), roc_star_count(U64), roc_star_name(U64);

static U64 all(U64 n) { return roc_star_run(n) + roc_star_count(n) + roc_star_name(n); }
#ifdef _WIN32
int mainCRTStartup(void) { return (int)all(1); }
#elif defined(__APPLE__)
int main(void) { return (int)all(1); }
#else
void _start(void) { for (U64 n = 0;; n++) all(n); }
#endif
void roc_alloc(void) {}
void roc_crashed(void) {}
void roc_dbg(void) {}
void roc_dealloc(void) {}
void roc_expect_failed(void) {}
void roc_realloc(void) {}
