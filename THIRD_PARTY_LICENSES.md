# Third-party software in roc-star platform inputs

The native files generated into release bundles contain or link the following
third-party software. The platform bundle includes this notice.

| Component | Bundled inputs | License |
| --- | --- | --- |
| LLVM libFuzzer | `libfuzzer.a`, `libfuzzer.lib` | Apache-2.0 WITH LLVM-exception ([LLVM license](https://llvm.org/LICENSE.txt)) |
| LLVM libc++, libc++abi, libunwind, and compiler-rt | `libc++.a`, `libc++abi.a`, `libunwind.a`, `libcompiler_rt.a`, `c++.lib`, `c++abi.lib`, `unwind.lib`, `compiler_rt.lib` | Apache-2.0 WITH LLVM-exception ([LLVM license](https://llvm.org/LICENSE.txt)) |
| musl libc | `crt1.o`, `libc.a` | MIT; Copyright © 2005-2020 Rich Felker and contributors ([musl copyright and license](https://git.musl-libc.org/cgit/musl/tree/COPYRIGHT)) |
| MinGW-w64 runtime and Windows DLL import stubs | `crt2.obj`, `libmingw32.lib`, `api-ms-win-crt-*-l1-1-0.lib`, `advapi32.lib`, `bcrypt.lib`, `kernel32.lib`, `ntdll.lib`, `psapi.lib`, `shell32.lib`, `user32.lib`, `ws2_32.lib` | ZPL-2.1 and Public Domain, with MIT and BSD-licensed runtime subcomponents such as winpthreads, getopt, and pformat ([MinGW-w64 license](https://sourceforge.net/p/mingw-w64/mingw-w64/ci/master/tree/COPYING)) |
| Zig runtime | `libzigc.a`, `zigc.lib`, compiler runtime contributions, and the C malloc wrapper adapted into `src/c_malloc.zig` | MIT; Copyright © Zig contributors ([Zig license](https://github.com/ziglang/zig/blob/LICENSE)) |

`libfuzzer.a` and `libfuzzer.lib` are built from the checksum-pinned
`libfuzzer-sys` source archive. That crate's wrapper code is dual-licensed under
MIT or Apache-2.0; the Roc platform does not include the Rust wrapper code in
its native runtime.

The Apple Silicon target dynamically links only Apple system libraries,
including `libSystem`; no Apple SDK library is redistributed.

The Windows x64 (`x64mingw`) target dynamically links only Windows system DLLs
and UCRT API sets through import stubs generated from Zig's bundled MinGW-w64
definitions; no Microsoft Windows SDK or MSVC library is redistributed.

The generated HTML and PDF documentation uses the shared documentation action
from roc-automation at revision
`26b692c5ce341efd5633793079d70c9e04559eac`. Its Space Grotesk and Plus
Jakarta Sans fonts are licensed under the SIL Open Font License 1.1. Generated
sites retain both complete font license texts beside the redistributed files.
