# Windows x64 (`x64mingw`) Linker Inputs

Build the native Windows x64 host, libFuzzer, MinGW-w64 UCRT + LLVM runtime,
and Windows system DLL import stubs locally using the pinned Zig release from
`scripts/native-deps.json`:

```powershell
powershell -ExecutionPolicy Bypass -File scripts/build_windows.ps1
```

No Visual Studio, MSVC, or Windows SDK installation is required. The script:

1. Downloads and verifies the pinned `libfuzzer-sys` source archive and builds
   `libfuzzer.lib` for `x86_64-windows-gnu`, with
   `src/windows_fuzzer_command.cpp` in place of its shell commands.
2. Extracts Zig's bundled open-source MinGW-w64 UCRT and LLVM C++/unwind/rt
   runtime (`crt2.obj`, `c++.lib`, `c++abi.lib`, `unwind.lib`, `libmingw32.lib`,
   `zigc.lib`, `compiler_rt.lib`, and the `api-ms-win-crt-*-l1-1-0.lib` stubs).
3. Generates pure COFF DLL import stubs (`advapi32.lib`, `bcrypt.lib`,
   `kernel32.lib`, `ntdll.lib`, `psapi.lib`, `shell32.lib`, `user32.lib`,
   `ws2_32.lib`) from Zig's bundled MinGW-w64 `.def`/`.def.in` definitions via
   `zig dlltool`, verifying that every stub contains import records only and no
   code sections.
4. Compiles `src/main.zig`, `src/windows.c`, and `src/sqlite/report_sqlite.c`
   into `host.lib` and writes `SHA256SUMS`.

Re-run with `-HostOnly` after editing host code without rebuilding the runtime
or stubs, or pass `-Optimize Debug` for an unoptimized debug host build.

The generated `*.lib`, `*.obj`, and `SHA256SUMS` files are ignored by Git.
Target builds with Roc `0.1.0` automatically select `x64mingw` on Windows x64.
