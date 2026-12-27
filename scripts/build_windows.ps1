# Build the native x64mingw inputs purely with the pinned Zig toolchain
# (MinGW-w64 UCRT + LLVM runtime + dlltool Windows system DLL import stubs).
# No Visual Studio, MSVC, or Windows SDK installation is required.
[CmdletBinding()]
param(
    [switch]$HostOnly,
    [ValidateSet('ReleaseFast', 'ReleaseSafe', 'Debug')]
    [string]$Optimize = 'ReleaseFast',
    [string]$Zig = 'zig'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$target = Join-Path $root 'platform\targets\x64mingw'
$work = Join-Path $root 'out\windows'
$deps = Get-Content (Join-Path $PSScriptRoot 'native-deps.json') -Raw | ConvertFrom-Json

$version = (& $Zig version).Trim()
if ($LASTEXITCODE -ne 0) { throw "Cannot run Zig executable '$Zig'." }
if ($version -ne $deps.zig_version) { throw "Expected Zig $($deps.zig_version), found $version" }

$zigEnv = (& $Zig env | Out-String)
if ($LASTEXITCODE -ne 0 -or $zigEnv -notmatch '\.lib_dir\s*=\s*"([^"]+)"') {
    throw 'Cannot determine Zig lib_dir from `zig env`.'
}
$zigLibDir = $Matches[1] -replace '\\\\', '\'

$runtimeFiles = @(
    'crt2.obj',
    'c++.lib',
    'c++abi.lib',
    'unwind.lib',
    'libmingw32.lib',
    'zigc.lib',
    'compiler_rt.lib',
    'api-ms-win-crt-conio-l1-1-0.lib',
    'api-ms-win-crt-convert-l1-1-0.lib',
    'api-ms-win-crt-environment-l1-1-0.lib',
    'api-ms-win-crt-filesystem-l1-1-0.lib',
    'api-ms-win-crt-heap-l1-1-0.lib',
    'api-ms-win-crt-locale-l1-1-0.lib',
    'api-ms-win-crt-math-l1-1-0.lib',
    'api-ms-win-crt-multibyte-l1-1-0.lib',
    'api-ms-win-crt-private-l1-1-0.lib',
    'api-ms-win-crt-process-l1-1-0.lib',
    'api-ms-win-crt-runtime-l1-1-0.lib',
    'api-ms-win-crt-stdio-l1-1-0.lib',
    'api-ms-win-crt-string-l1-1-0.lib',
    'api-ms-win-crt-time-l1-1-0.lib',
    'api-ms-win-crt-utility-l1-1-0.lib'
)

$win32Stubs = @(
    'advapi32',
    'bcrypt',
    'kernel32',
    'ntdll',
    'psapi',
    'shell32',
    'user32',
    'ws2_32'
)

$allInputs = @(
    'crt2.obj',
    'host.lib',
    'libfuzzer.lib',
    'c++.lib',
    'c++abi.lib',
    'unwind.lib',
    'libmingw32.lib',
    'zigc.lib',
    'compiler_rt.lib',
    'api-ms-win-crt-conio-l1-1-0.lib',
    'api-ms-win-crt-convert-l1-1-0.lib',
    'api-ms-win-crt-environment-l1-1-0.lib',
    'api-ms-win-crt-filesystem-l1-1-0.lib',
    'api-ms-win-crt-heap-l1-1-0.lib',
    'api-ms-win-crt-locale-l1-1-0.lib',
    'api-ms-win-crt-math-l1-1-0.lib',
    'api-ms-win-crt-multibyte-l1-1-0.lib',
    'api-ms-win-crt-private-l1-1-0.lib',
    'api-ms-win-crt-process-l1-1-0.lib',
    'api-ms-win-crt-runtime-l1-1-0.lib',
    'api-ms-win-crt-stdio-l1-1-0.lib',
    'api-ms-win-crt-string-l1-1-0.lib',
    'api-ms-win-crt-time-l1-1-0.lib',
    'api-ms-win-crt-utility-l1-1-0.lib',
    'advapi32.lib',
    'bcrypt.lib',
    'kernel32.lib',
    'ntdll.lib',
    'psapi.lib',
    'shell32.lib',
    'user32.lib',
    'ws2_32.lib'
)

function Assert-ImportStubOnly([string]$libPath) {
    $buf = [IO.File]::ReadAllBytes($libPath)
    if ($buf.Length -lt 8 -or [Text.Encoding]::ASCII.GetString($buf, 0, 8) -ne "!<arch>`n") {
        throw "Not a COFF archive: $libPath"
    }
    $pos = 8
    $imports = 0
    $descriptors = 0
    $codeSections = 0
    while ($pos + 60 -le $buf.Length) {
        $mname = [Text.Encoding]::ASCII.GetString($buf, $pos, 16).Trim()
        $msize = [int]([Text.Encoding]::ASCII.GetString($buf, $pos + 48, 10).Trim())
        $doff = $pos + 60
        if ($mname -ne '/' -and $mname -ne '//') {
            if ($msize -ge 4 -and $buf[$doff] -eq 0 -and $buf[$doff + 1] -eq 0 -and
                $buf[$doff + 2] -eq 0xFF -and $buf[$doff + 3] -eq 0xFF) {
                $imports++
            } else {
                $descriptors++
                $numSect = [BitConverter]::ToUInt16($buf, $doff + 2)
                $optSize = [BitConverter]::ToUInt16($buf, $doff + 16)
                $sbase = $doff + 20 + $optSize
                for ($i = 0; $i -lt $numSect; $i++) {
                    $chars = [BitConverter]::ToUInt32($buf, $sbase + $i * 40 + 36)
                    if (($chars -band 0x20) -ne 0) { $codeSections++ }
                }
            }
        }
        $pos = $doff + $msize
        if (($pos % 2) -eq 1) { $pos++ }
    }
    if ($imports -eq 0 -or $descriptors -ne 3 -or $codeSections -ne 0) {
        throw "Import stub validation failed for ${libPath}: imports=$imports descriptors=$descriptors code_sections=$codeSections"
    }
}

New-Item -ItemType Directory -Force -Path $work, $target | Out-Null
$globalCache = Join-Path $work 'zig-global'
$localCache = Join-Path $work 'zig-local'
New-Item -ItemType Directory -Force -Path $globalCache, $localCache | Out-Null

Push-Location $work
$oldGlobal = $env:ZIG_GLOBAL_CACHE_DIR
$oldLocal = $env:ZIG_LOCAL_CACHE_DIR
try {
    $env:ZIG_GLOBAL_CACHE_DIR = $globalCache
    $env:ZIG_LOCAL_CACHE_DIR = $localCache

    if (!$HostOnly) {
        # 1. Fetch, verify, and compile pinned libFuzzer for x86_64-windows-gnu.
        $dep = $deps.libfuzzer
        $crate = Join-Path $work "libfuzzer-sys-$($dep.version).crate"
        if (!(Test-Path $crate)) {
            Invoke-WebRequest -Uri $dep.url -OutFile $crate -UseBasicParsing
        }
        $actualHash = (Get-FileHash $crate -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne $dep.sha256.ToLowerInvariant()) {
            throw "Checksum mismatch for ${crate}: got $actualHash, expected $($dep.sha256)"
        }
        $sourceRel = "libfuzzer-sys-$($dep.version)/libfuzzer"
        tar.exe -xf $crate $sourceRel
        if ($LASTEXITCODE -ne 0) { throw 'Cannot extract libFuzzer source archive.' }

        $fuzzerObjDir = Join-Path $work 'libfuzzer-obj'
        if (Test-Path $fuzzerObjDir) { Remove-Item -Recurse -Force $fuzzerObjDir }
        New-Item -ItemType Directory -Force -Path $fuzzerObjDir | Out-Null

        $sources = Get-ChildItem (Join-Path $work $sourceRel) -Filter '*.cpp' |
            Where-Object { $_.Name -ne 'FuzzerInterceptors.cpp' } |
            Sort-Object Name
        $fuzzerObjs = @()
        $idx = 0
        foreach ($src in $sources) {
            $obj = Join-Path $fuzzerObjDir "fuzzer-$idx.o"
            # src/fuzzer_command.cpp takes the place of these functions.
            $renamed = @(if ($src.Name -eq 'FuzzerUtilWindows.cpp') { '-DExecuteCommand=ExecuteCommandInShell' })
            # Clear the random Zig temporary path in CodeView even with -g0.
            & $Zig c++ -target x86_64-windows-gnu -mcpu=baseline -std=c++17 -O2 -g0 '-object-file-name=' @renamed `
                -fno-omit-frame-pointer -w -c $src.FullName -o $obj
            if ($LASTEXITCODE -ne 0) { throw "Cannot compile libFuzzer source $($src.Name)." }
            $fuzzerObjs += $obj
            $idx++
        }
        $adapterObj = Join-Path $fuzzerObjDir 'fuzzer_command.o'
        & $Zig c++ -target x86_64-windows-gnu -mcpu=baseline -std=c++17 -O2 -g0 '-object-file-name=' `
            -fno-omit-frame-pointer -w -I (Join-Path $work $sourceRel) `
            -c "$root\src\fuzzer_command.cpp" -o $adapterObj
        if ($LASTEXITCODE -ne 0) { throw 'Cannot compile src/fuzzer_command.cpp.' }
        $fuzzerObjs += $adapterObj
        $libfuzzerOut = Join-Path $target 'libfuzzer.lib'
        if (Test-Path $libfuzzerOut) { Remove-Item -Force $libfuzzerOut }
        & $Zig ar rcsD $libfuzzerOut @fuzzerObjs
        if ($LASTEXITCODE -ne 0) { throw 'Cannot archive libfuzzer.lib.' }

        # 2. Bootstrap Zig's bundled open-source MinGW-w64 UCRT + LLVM C++/unwind runtime.
        $seedDir = Join-Path $work 'runtime-seed'
        New-Item -ItemType Directory -Force -Path $seedDir | Out-Null
        $seedCpp = Join-Path $seedDir 'seed.cpp'
        $seedExe = Join-Path $seedDir 'seed.exe'
        [IO.File]::WriteAllText($seedCpp, "#include <iostream>`n#include <stdexcept>`nint main() { try { throw 42; } catch (int n) { return n == 42 ? 0 : 1; } }`n")

        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        # Keep worker IDs out of the COFF symbols, even with a warm parallel cache.
        $vout = & $Zig build-exe -j1 -target x86_64-windows-gnu -mcpu=baseline -O ReleaseFast `
            -fstrip --verbose-link $seedCpp -lc++ -lc --global-cache-dir "$globalCache\runtime-j1" `
            "-femit-bin=$seedExe" 2>&1
        $seedExit = $LASTEXITCODE
        $ErrorActionPreference = $prevPref
        if ($seedExit -ne 0) {
            $vout | ForEach-Object { Write-Error $_.ToString() }
            throw 'Cannot bootstrap Zig x86_64-windows-gnu runtime.'
        }

        $lldLine = ($vout | ForEach-Object { $_.ToString() }) |
            Where-Object { $_ -match 'lld-link' } |
            Select-Object -First 1
        if (!$lldLine) { throw 'Zig verbose link output did not include an lld-link command.' }

        $foundRuntime = @{}
        $globalPrefix = [IO.Path]::GetFullPath($globalCache)
        foreach ($tok in ($lldLine -split '\s+')) {
            $clean = $tok.Trim('"')
            if (!$clean) { continue }
            $leaf = Split-Path -Leaf $clean
            if ($runtimeFiles -contains $leaf -and !$foundRuntime.ContainsKey($leaf) -and (Test-Path $clean)) {
                $resolved = (Resolve-Path $clean).Path
                if (!$resolved.StartsWith($globalPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "Runtime input $resolved escaped private Zig cache $globalPrefix."
                }
                Copy-Item $resolved (Join-Path $target $leaf) -Force
                $foundRuntime[$leaf] = $true
            }
        }
        $missingRuntime = $runtimeFiles | Where-Object { !$foundRuntime.ContainsKey($_) }
        if ($missingRuntime.Count -gt 0) {
            throw "Missing Zig runtime inputs: $($missingRuntime -join ', ')"
        }

        # 3. Generate pure COFF DLL import stubs for Windows system DLLs from Zig's
        #    bundled MinGW-w64 definitions (no Windows SDK required).
        $mingwDir = Join-Path $zigLibDir 'libc\mingw'
        $commonDir = Join-Path $mingwDir 'lib-common'
        $defIncDir = Join-Path $mingwDir 'def-include'
        $stubDir = Join-Path $work 'dll-stubs'
        if (Test-Path $stubDir) { Remove-Item -Recurse -Force $stubDir }
        New-Item -ItemType Directory -Force -Path $stubDir | Out-Null

        foreach ($dll in $win32Stubs) {
            $defOut = Join-Path $stubDir "$dll.def"
            $libOut = Join-Path $target "$dll.lib"
            $defIn = Join-Path $commonDir "$dll.def.in"
            $defPlain = Join-Path $commonDir "$dll.def"
            if (Test-Path $defIn) {
                & $Zig cc -E -P -w -xc -D__x86_64__ -I $defIncDir $defIn -o $defOut
                if ($LASTEXITCODE -ne 0) { throw "Cannot preprocess MinGW definition for $dll." }
            } elseif (Test-Path $defPlain) {
                Copy-Item $defPlain $defOut -Force
            } else {
                throw "Zig does not bundle a MinGW definition for $dll."
            }
            # Strip 32-bit x86 stdcall @N suffixes from shared lib-common .def files
            # (preserving space-separated ordinal exports such as `ord_1000 @1000`).
            $defText = [IO.File]::ReadAllText($defOut)
            $defText = [regex]::Replace($defText, '(?<=\S)@\d+', '')
            [IO.File]::WriteAllText($defOut, $defText)
            if (Test-Path $libOut) { Remove-Item -Force $libOut }
            & $Zig dlltool -m i386:x86-64 -d $defOut -l $libOut
            if ($LASTEXITCODE -ne 0) { throw "Cannot generate import stub $dll.lib." }
            Assert-ImportStubOnly $libOut
        }
    }

    foreach ($req in ($allInputs | Where-Object { $_ -ne 'host.lib' })) {
        if (!(Test-Path (Join-Path $target $req))) {
            throw "Missing $req in $target. Run without -HostOnly first."
        }
    }

    # 4. Compile the dashboard to wasm32 and compress it for embedding in host.lib.
    $reportDir = Join-Path $root 'report\app'
    $wasmOut = Join-Path $work 'app.wasm'
    $wasmGzOut = Join-Path $root 'src\perf\assets\app.wasm.gz'
    Push-Location $reportDir
    try {
        & roc check main.roc
        if ($LASTEXITCODE -ne 0) { throw 'Dashboard check (report/app/main.roc) failed.' }
        & roc build --target=wasm32 --opt=size main.roc "--output=$wasmOut"
        if ($LASTEXITCODE -ne 0) { throw 'Cannot compile report/app/main.roc to wasm32.' }
    } finally {
        Pop-Location
    }
    $inStream = [IO.File]::OpenRead($wasmOut)
    try {
        $outStream = [IO.File]::Create($wasmGzOut)
        try {
            $gzip = New-Object IO.Compression.GZipStream($outStream, [IO.Compression.CompressionLevel]::Optimal)
            try {
                $inStream.CopyTo($gzip)
            } finally {
                $gzip.Dispose()
            }
        } finally {
            $outStream.Dispose()
        }
    } finally {
        $inStream.Dispose()
    }

    # 5. Build the roc-star native host (Zig + Windows runtime + SQLite) for x86_64-windows-gnu.
    $hostWork = Join-Path $work 'host-obj'
    if (Test-Path $hostWork) { Remove-Item -Recurse -Force $hostWork }
    New-Item -ItemType Directory -Force -Path $hostWork | Out-Null

    $rawHost = Join-Path $hostWork 'zig_host.lib'
    $stripFlag = if ($Optimize -eq 'Debug') { '-fno-strip' } else { '-fstrip' }
    # Zig applies the target, the optimisation mode and the other per-module
    # options only to the modules named after them, so they come before -M.
    & $Zig build-lib -j1 -target x86_64-windows-gnu -mcpu=baseline -O $Optimize $stripFlag `
        "-I$root\src\sqlite" "-Mroot=$root\src\main.zig" "-femit-bin=$rawHost" -fcompiler-rt -lc
    if ($LASTEXITCODE -ne 0) { throw 'Cannot compile roc-star Zig host.' }

    # Flatten Zig's temporary archive member path to a stable filename.
    $extractDir = Join-Path $hostWork 'extract'
    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null
    Push-Location $extractDir
    try {
        & $Zig ar x $rawHost
        if ($LASTEXITCODE -ne 0) { throw 'Cannot unpack zig_host.lib.' }
    } finally {
        Pop-Location
    }
    $zigObjs = Get-ChildItem $extractDir -File | Sort-Object Name
    if ($zigObjs.Count -eq 0) { throw 'zig_host.lib contained no object files.' }

    $windowsObj = Join-Path $hostWork 'windows.o'
    & $Zig cc -target x86_64-windows-gnu -mcpu=baseline -fms-extensions -O2 -g0 `
        -c "$root\src\windows.c" -o $windowsObj
    if ($LASTEXITCODE -ne 0) { throw 'Cannot compile src/windows.c.' }

    $sqliteObj = Join-Path $hostWork 'report_sqlite.o'
    & $Zig cc -target x86_64-windows-gnu -mcpu=baseline -O2 -g0 `
        "-I$root\src\sqlite" -c "$root\src\sqlite\report_sqlite.c" -o $sqliteObj
    if ($LASTEXITCODE -ne 0) { throw 'Cannot compile src/sqlite/report_sqlite.c.' }

    $hostOut = Join-Path $target 'host.lib'
    if (Test-Path $hostOut) { Remove-Item -Force $hostOut }
    $hostArchiveArgs = @($zigObjs | ForEach-Object { $_.FullName }) + @($windowsObj, $sqliteObj)
    & $Zig ar rcsD $hostOut @hostArchiveArgs
    if ($LASTEXITCODE -ne 0) { throw 'Cannot archive host.lib.' }

    # 6. Record SHA256SUMS for every x64mingw target input.
    $manifestLines = foreach ($name in $allInputs) {
        $hash = (Get-FileHash (Join-Path $target $name) -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $name"
    }
    [IO.File]::WriteAllText((Join-Path $target 'SHA256SUMS'), ($manifestLines -join "`n") + "`n")
    Write-Host "Built x64mingw target inputs ($($allInputs.Count) files) in $target"
} finally {
    $env:ZIG_GLOBAL_CACHE_DIR = $oldGlobal
    $env:ZIG_LOCAL_CACHE_DIR = $oldLocal
    Pop-Location
}
