#!/usr/bin/env roc-stable
app [main!] {
	ansi: "https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
	arg_path: "https://github.com/roc-lang/path/releases/download/4.0.0/7YfABZPwJAXtLBY2vm8FqMyGAtNxncCJ65HdNKHFGNnE.tar.zst",
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	deflate: "https://github.com/lukewilliamboswell/roc-deflate/releases/download/0.6.0-rc2/CQoQh2ycoMgMbrkSnQJdsEhWjp67fYrT7hWwgQXynEBy.tar.zst",
	roc: "0.1.0",
	tar: "https://github.com/lukewilliamboswell/roc-tar/releases/download/0.0.3-rc1/8egXmMy7h6TTkRzUmxWygp2GnPe4mBSNGy5Q2ZZYkppu.tar.zst",
	weaver: "https://github.com/lukewilliamboswell/weaver/releases/download/0.10.2/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
	zip: "https://github.com/lukewilliamboswell/roc-zip/releases/download/0.3.0-rc6/CxK9QaRb2VBQn2hKHAmSQ1zFYW2AGNC6XLuDXeHDamZY.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import deflate.Gzip
import weaver.Base exposing [InvalidValue]
import weaver.Cli
import weaver.Opt
import src/Archive
import src/CliValues
import src/Files
import src/Identity
import src/Integrity
import src/LibrarySource
import src/PlatformInputs
import src/Project
import src/LinkInputs
import src/Script
import src/WeaverCli
import src/NativeDeps

main! = |raw_args| {
	options = match WeaverCli.parse!(cli_parser, raw_args)? {
		Run(parsed) => parsed
		Exit => return Ok({})
	}
	root = Project.root!()?
	dependencies = NativeDeps.current
	library_source = options.libraries
	mode = build_mode!(options.host_only, options.libraries_only, library_source)?
	specs = if (options.target_specs.is_empty()) [Project.host_target!()?.spec()] else options.target_specs
	# Zig sees its search path and a home for its cache, and nothing else. On
	# macOS a development shell sets SDKROOT, and the compiler would record that
	# SDK's version in every object it writes.
	zig = Script.sealed_command!(Path.to_os_str(options.zig), ["PATH", "HOME"])?
	ar = match options.ar {
		CustomAr(program) => Cmd.new(Path.to_os_str(program))
		DefaultAr => zig.cmd(["ar"])
	}
	libfuzzer_source = match options.libfuzzer_source {
		LocalSource(path) if library_source == LibrarySource.Source => LocalSource(Path.absolute!(path)?)
		LocalSource(_) => return Script.fail!("--libfuzzer-source can only be used with --libraries source")
		PinnedSource => PinnedSource
	}
	build = { ar, dependencies, libfuzzer_source, library_source, mode, root, specs, zig }

	Script.info!("PLAN", build_summary(build))?
	prepare_glue!(build)?
	Env.with_temp_dir!(|work| build_targets!(build, work))?
	Script.pass!("platform inputs are ready")
}

build_summary = |build| {
	target_names = Str.join_with(build.specs.map(|spec| spec.target.name()), ", ")
	mode = match build.mode {
		Complete => "linker inputs and platform host"
		HostOnly => "platform host using existing libraries"
		LibrariesOnly => "linker inputs only"
	}
	"prepare ${mode} for ${target_names}"
}

cli_parser = Cli.assert_valid(
	Cli.finish(
		{
			ar: Cli.map(
				Opt.maybe({ short: "", long: "ar", help: "Use this archiver instead of `zig ar`.", type: "path", parser: CliValues.path }),
				|value| match value {
					Ok(program) => CustomAr(program)
					Err(NoValue) => DefaultAr
				},
			),
			host_only: Opt.flag({ short: "", long: "host-only", help: "Build a fresh host around already extracted candidate libraries." }),
			libraries: Opt.single({
				short: "",
				long: "libraries",
				help: "Use `release` libraries or build from `source`. [default: release]",
				type: "library-source",
				parser: parse_library_source_arg,
				default: Value(LibrarySource.default),
			}),
			libraries_only: Opt.flag({ short: "", long: "libraries-only", help: "Build only linker inputs for the independent release workflow." }),
			libfuzzer_source: Cli.map(
				Opt.maybe({ short: "", long: "libfuzzer-source", help: "Use a local libFuzzer source tree instead of the pinned source archive.", type: "path", parser: CliValues.path }),
				|value| match value {
					Ok(path) => LocalSource(path)
					Err(NoValue) => PinnedSource
				},
			),
			target_specs: Opt.list({
				short: "",
				long: "target",
				help: "Target to generate; repeat to build more than one.",
				type: "target",
				parser: parse_target_spec_arg,
			}),
			zig: Opt.single({ short: "", long: "zig", help: "Zig executable. [default: zig]", type: "path", parser: CliValues.path, default: Value(Path.utf8("zig")) }),
		}.Cli,
		{
			name: "build-platform",
			version: "development",
			authors: [],
			description: "Prepare the linker inputs and host archive required by the roc-star platform.",
			text_style: Plain,
		},
	),
)

parse_library_source_arg : _ -> Try(LibrarySource.LibrarySource, [InvalidNumStr, InvalidValue(Str), InvalidUtf8])
parse_library_source_arg = |argument| CliValues.parse(argument, LibrarySource.parse, "expected release or source")

parse_target_spec_arg : _ -> Try(Project.TargetSpec, [InvalidNumStr, InvalidValue(Str), InvalidUtf8])
parse_target_spec_arg = |argument|
	match CliValues.parse(argument, Project.Target.parse, "unknown platform target") {
		Ok(target) => Ok(target.spec())
		Err(err) => Err(err)
	}

build_mode! = |host_only, libraries_only, library_source|
	if host_only and (libraries_only or library_source != LibrarySource.Release) {
		Script.fail!("--host-only uses existing release libraries, so it cannot be combined with --libraries-only or --libraries source")
	} else if libraries_only and library_source != LibrarySource.Source {
		Script.fail!("--libraries-only builds libraries from source; add --libraries source")
	} else if host_only {
		Ok(HostOnly)
	} else if libraries_only {
		Ok(LibrariesOnly)
	} else {
		Ok(Complete)
	}

## The host is compiled against the committed bindings and never generates
## them, so it builds the same way on every runner. scripts/check_glue.roc
## regenerates and compares them.
prepare_glue! = |build| {
	generated = Path.join(Path.join(build.root, "src"), "roc_platform_abi.zig")
	if build.mode == LibrariesOnly or Path.is_file!(generated)? {
		Ok({})
	} else {
		Script.fail!("the committed host bindings are missing at ${Path.display(generated)}; restore the file or run `blueprint run check-glue -- --update`")
	}
}

build_targets! = |build, work| {
	libfuzzer = if build.library_source == LibrarySource.Source {
		verify_zig_version!(build)?
		Available(resolve_libfuzzer_source!(build, work)?)
	} else {
		NotNeeded
	}
	dashboard_wasm = if build.mode != LibrariesOnly {
		Built(build_dashboard_wasm!(build.root, work)?)
	} else {
		NotNeeded
	}
	for spec in build.specs {
		Script.info!("TARGET", "preparing ${Project.Target.name(spec.target)}")?
		prepare_target!(build, work, spec, libfuzzer, dashboard_wasm)?
	}
	Ok({})
}

## Compile the dashboard to wasm32 and compress it for embedding in the host.
## Leaving `app.wasm.gz` out of the source tree keeps it out of git while
## `src/perf/assets/STAMP` and `check-report` still verify its digest.
build_dashboard_wasm! = |root, work| {
	source = Path.join(root, "report/app")
	wasm = Path.join(work, "app.wasm")
	packed = Path.join(work, "app.wasm.gz")
	roc = Script.roc!()?
	Script.info!("DASHBOARD", "building report/app/main.roc to wasm32")?
	roc.cmd(["check", "main.roc"].map(OsStr.from_str)).cwd(source).call!()?
	roc.cmd(["build", "--target=wasm32", "--opt=size", "main.roc", "--output=${Path.display(wasm)}"].map(OsStr.from_str)).cwd(source).call!()?
	Path.write_bytes!(packed, Gzip.compress(Path.read_bytes!(wasm)?, 12))?
	Ok(packed)
}

verify_zig_version! = |build| {
	installed = Script.trim(Str.from_utf8_lossy(build.zig.capture!(["version"], build.root, [])?))
	expected = build.dependencies.zig_version
	if installed == expected {
		Ok({})
	} else {
		Script.fail!("building libraries from source requires Zig ${expected}, but ${installed} is installed; pass the correct executable with --zig")
	}
}

prepare_target! = |build, work, spec, libfuzzer, dashboard_wasm| {
	if build.mode != HostOnly {
		match libfuzzer {
			Available(source) => {
				Script.info!("LIBRARIES", "building libFuzzer and the Zig runtime for ${Project.Target.name(spec.target)}")?
				build_libraries!(build.root, build.zig, build.ar, source, work, spec)?
			}
			NotNeeded => {
				Script.info!("LIBRARIES", "restoring the reviewed release libraries for ${Project.Target.name(spec.target)}")?
				LinkInputs.install!(build.root, spec.target, Path.join(build.root, ".test-cache/native-libraries"))?
			}
		}
	}
	if build.mode != LibrariesOnly {
		Script.info!("HOST", "building the Roc platform host for ${Project.Target.name(spec.target)}")?
		build_host!(build.root, build.zig, build.ar, work, spec, dashboard_wasm)?
		manifest = PlatformInputs.write_manifest!(build.root, spec)?
		Script.pass!("recorded platform input checksums in ${Path.display(manifest)}")?
	}
	Ok({})
}

resolve_libfuzzer_source! = |build, work|
	match build.libfuzzer_source {
		LocalSource(path) => validate_libfuzzer_source!(path)
		PinnedSource => fetch_pinned_libfuzzer!(build.root, build.dependencies.libfuzzer, work)
	}

fetch_pinned_libfuzzer! = |root, dependency, work| {
	extract_root = Path.join(Path.join(root, ".test-cache"), "libfuzzer-source")
	source = Path.join(Path.join(extract_root, "libfuzzer-sys-${dependency.version}"), "libfuzzer")
	if Path.is_file!(Path.join(source, "FuzzerMain.cpp"))? {
		return Ok(source)
	}
	Script.info!("DOWNLOAD", "fetching the pinned libFuzzer ${dependency.version} source archive")?
	archive = Path.join(work, "libfuzzer-sys-${dependency.version}.crate")
	Script.command("curl").run!(["--fail", "--location", "--silent", "--show-error", "--output", Path.to_os_str(archive), OsStr.from_str(dependency.url)])?
	actual = Integrity.digest!(archive)?
	expected = dependency.sha256.to_str()
	if actual != expected {
		return Err(LibfuzzerChecksumMismatch(expected, actual))
	}
	if Path.exists!(source)? {
		Path.delete_all!(source)?
	}
	_ = Archive.extract_under!(Archive.Format.Tar, archive, "libfuzzer-sys-${dependency.version}/libfuzzer", source, libfuzzer_archive_limit)?
	validate_libfuzzer_source!(source)
}

## The most the libFuzzer crate may hold, decompressed. 0.4.5 holds 572 kB.
libfuzzer_archive_limit : U64
libfuzzer_archive_limit = 64 * 1024 * 1024

validate_libfuzzer_source! = |source|
	if (Path.is_file!(Path.join(source, "FuzzerMain.cpp"))?) Ok(source) else Err(IncompleteLibfuzzerSource(source))

build_libraries! : Path, Script.Command, Cmd.Command, Path, Path, Project.TargetSpec => Try({}, _)
build_libraries! = |root, zig, ar, source, work, spec| {
	directory = Project.Target.dir(spec.target, root)
	Path.create_all!(directory)?
	identity = Path.join(directory, "NATIVE_LIBRARIES.json")
	if Path.exists!(identity)? {
		Path.delete!(identity)?
	}
	libfuzzer_name = if (spec.target == Project.Target.X64Mingw) "libfuzzer.lib" else "libfuzzer.a"
	build_libfuzzer!(root, zig, ar, source, Path.join(directory, libfuzzer_name), work, spec)?
	copy_zig_runtime!(zig, ar, directory, work, spec)?
	if spec.target == Project.Target.X64Mingw {
		build_windows_import_stubs!(zig, directory, work)
	} else {
		Ok({})
	}
}

## The pinned sources, unedited, and this repository's adapters. The
## engine's own `ExecuteCommand`, which goes through a shell, is renamed where it
## is defined, and `src/fuzzer_command.cpp` takes its place.
build_libfuzzer! : Path, Script.Command, Cmd.Command, Path, Path, Path, Project.TargetSpec => Try({}, _)
build_libfuzzer! = |root, zig, ar, source, output, work, spec| {
	object_dir = Path.join(work, "${Project.Target.name(spec.target)}-libfuzzer-objects")
	Path.create_all!(object_dir)?
	cpps = Files.direct_files!(source)?.keep_if(
		|path| {
			name = Path.display(path)
			Script.ends_with(name, ".cpp") and !(Script.ends_with(name, "FuzzerInterceptors.cpp") and !spec.include_fuzzer_interceptors) and !(Script.ends_with(name, "FuzzerExtFunctionsDlsym.cpp") and spec.target == Project.Target.Arm64Mac)
		},
	)
	var $objects = []
	var $index = 0
	for cpp in cpps {
		object = Path.join(object_dir, "fuzzer-${$index.to_str()}.o")
		renamed = if (["FuzzerUtilDarwin.cpp", "FuzzerUtilLinux.cpp", "FuzzerUtilPosix.cpp", "FuzzerUtilWindows.cpp"].any(|name| Script.ends_with(Path.display(cpp), name))) ["-DExecuteCommand=ExecuteCommandInShell"] else []
		zig.run!(["c++", "-target", OsStr.from_str(spec.zig_target)].concat(cxx_target_args(root, spec)).concat(renamed).concat(["-std=c++17", "-O2", "-g0", "-fno-omit-frame-pointer", "-w", "-c", Path.to_os_str(cpp), "-o", Path.to_os_str(object)]))?
		$objects = $objects.append(object)
		$index = $index + 1
	}
	adapters = match spec.target {
		Arm64Mac => ["macos_fuzzer_ext_functions", "fuzzer_command"]
		_ => ["fuzzer_command"]
	}
	for name in adapters {
		adapter = Path.join(Path.join(root, "src"), "${name}.cpp")
		object = Path.join(object_dir, "${name}.o")
		zig.run!(["c++", "-target", OsStr.from_str(spec.zig_target)].concat(cxx_target_args(root, spec)).concat(["-I", Path.to_os_str(source), "-std=c++17", "-O2", "-g0", "-fno-omit-frame-pointer", "-w", "-c", Path.to_os_str(adapter), "-o", Path.to_os_str(object)]))?
		$objects = $objects.append(object)
	}
	if Path.exists!(output)? {
		Path.delete!(output)?
	}
	ar.args([archive_flags, Path.to_os_str(output)].concat($objects.map(Path.to_os_str))).call!()
}

## Every library is byte-reproducible: the same sources, Zig release and flags
## give the same bytes on any machine, in any directory, at any time.
## Keep the build's surroundings out of the output:
##
## * Debug information records the absolute paths of Zig's installation, its
##   cache and the working directory, so nothing is compiled with it: `-g0` for
##   C and C++ and `-fstrip` for the runtime probe. The
##   host keeps its symbols and is built in a fixed directory instead; see
##   `build_host!`.
## * Even with `-g0`, Clang writes Zig's random temporary object path into
##   the COFF CodeView S_OBJNAME record. Clear it with `-object-file-name=`.
## * Zig worker IDs affect private ELF and COFF symbols. Build the runtimes
##   with one worker in a separate cache (see `copy_zig_runtime!`).
## * Zig names an archive member after its cache path, which holds a hash of
##   those same directories and, for the host, a random one. `flatten_archive!`
##   renames members to their file names.
## * An archiver may record times and owners. `D` writes zeros.
##
## Zig also runs with a sealed environment; see `main!`.
archive_flags = "rcsD"

## Target-specific C/C++ flags. The macOS target uses the headers Zig bundles
## plus `src/macos_compat` (no Apple SDK). Windows `x64mingw` uses `-mcpu=baseline`
## without ELF `-fPIC`.
cxx_target_args : Path, Project.TargetSpec -> List(OsStr)
cxx_target_args = |root, spec| match spec.target {
	Arm64Mac => ["-isystem", Path.to_os_str(Path.join(root, "src/macos_compat")), "-fPIC"]
	X64Musl => ["-fPIC"]
	X64Mingw => ["-mcpu=baseline", "-object-file-name="]
}

windows_stub_dlls : List(Str)
windows_stub_dlls = ["advapi32", "bcrypt", "kernel32", "ntdll", "psapi", "shell32", "user32", "ws2_32"]

windows_stub_libs : List(Str)
windows_stub_libs = windows_stub_dlls.map(|name| "${name}.lib")

## Generate COFF DLL import stubs for the Windows system DLLs from Zig's
## bundled MinGW-w64 definitions via `zig dlltool`.
build_windows_import_stubs! : Script.Command, Path, Path => Try({}, _)
build_windows_import_stubs! = |zig, directory, work| {
	mingw = Path.join(Path.join(zig_lib_dir!(zig, work)?, "libc"), "mingw")
	common = Path.join(mingw, "lib-common")
	def_include = Path.join(mingw, "def-include")
	stub_work = Path.join(work, "x64mingw-dll-stubs")
	Path.create_all!(stub_work)?
	for dll in windows_stub_dlls {
		def_out = Path.join(stub_work, "${dll}.def")
		def_in = Path.join(common, "${dll}.def.in")
		def_plain = Path.join(common, "${dll}.def")
		raw_def = if Path.is_file!(def_in)? {
			zig.run!(["cc", "-target", "x86_64-windows-gnu", "-E", "-P", "-w", "-xc", "-D__x86_64__", "-I", Path.to_os_str(def_include), Path.to_os_str(def_in), "-o", Path.to_os_str(def_out)])?
			Path.read_utf8!(def_out)?
		} else if Path.is_file!(def_plain)? {
			Path.read_utf8!(def_plain)?
		} else {
			return Err(MissingMinGwDefinition(dll))
		}
		Path.write_utf8!(def_out, strip_stdcall_suffixes(raw_def))?
		lib_out = Path.join(directory, "${dll}.lib")
		if Path.exists!(lib_out)? {
			Path.delete!(lib_out)?
		}
		zig.run!(["dlltool", "-m", "i386:x86-64", "-d", Path.to_os_str(def_out), "-l", Path.to_os_str(lib_out)])?
	}
	Ok({})
}

## Strip 32-bit x86 stdcall `@N` suffixes from shared MinGW `.def` lines while
## preserving space-separated ordinal exports (such as `ord_1000 @1000`).
strip_stdcall_suffixes : Str -> Str
strip_stdcall_suffixes = |text| {
	bytes = text.to_utf8()
	len = bytes.len()
	var $out = []
	var $i = 0
	while $i < len {
		byte = bytes.get($i) ?? 0
		prev = if ($i > 0) (bytes.get($i - 1) ?? 0) else 0
		is_attached_at = byte == '@' and $i > 0 and prev != ' ' and prev != '\t' and prev != '\n' and prev != '\r'
		if is_attached_at {
			var $j = $i + 1
			while $j < len {
				next = bytes.get($j) ?? 0
				if next >= '0' and next <= '9' {
					$j = $j + 1
				} else {
					break
				}
			}
			after = if ($j < len) (bytes.get($j) ?? 0) else '\n'
			ends_token = after == ' ' or after == '\t' or after == '\r' or after == '\n' or after == ';' or after == '='
			if $j > $i + 1 and ends_token {
				$i = $j
			} else {
				$out = $out.append(byte)
				$i = $i + 1
			}
		} else {
			$out = $out.append(byte)
			$i = $i + 1
		}
	}
	Str.from_utf8_lossy($out)
}

## strip_stdcall_suffixes removes x86 @N suffixes while keeping ordinal exports.
expect strip_stdcall_suffixes("WSAPoll@12\nord_1000 @1000\nrecv@16\n") == "WSAPoll\nord_1000 @1000\nrecv\n"

## Rewrite an archive so that each member is named by its file name alone, in
## the original order. Members that share a file name keep it with a counter,
## as `clone.2.o`; musl's `libc.a` has two `clone.o`, and `libmingw32.lib` has
## duplicate `.obj` members.
flatten_archive! : Cmd.Command, Path, Path, Str => Try({}, _)
flatten_archive! = |ar, archive, work, label| {
	listed = Str.from_utf8_lossy(Script.run_capture!(ar, ["t", Path.to_os_str(archive)], work, [])?)
	members = Str.split_on(listed, "\n").map(Script.trim).keep_if(|member| !member.is_empty())
	if !members.any(|member| member.contains("/") or member.contains("\\")) {
		return Ok({})
	}
	extracted = Path.join(work, "${label}-members")
	renamed = Path.join(extracted, "flat")
	Path.create_all!(renamed)?
	var $seen = []
	var $flat = []
	for member in members {
		normalized = Str.replace_each(member, "\\", "/")
		base = Str.split_on(normalized, "/").last().map_err(|_| EmptyArchiveMember(Path.display(archive)))?
		# `P` matches the full member name, which is what tells duplicates apart.
		_ = Script.run_capture!(ar, ["xP", Path.to_os_str(archive), OsStr.from_str(member)], extracted, [])?
		earlier = $seen.keep_if(|name| name == base).len()
		name = if earlier == 0 {
			base
		} else if Script.ends_with(base, ".obj") {
			Str.replace_each(base, ".obj", ".${(earlier + 1).to_str()}.obj")
		} else {
			Str.replace_each(base, ".o", ".${(earlier + 1).to_str()}.o")
		}
		$seen = $seen.append(base)
		Path.rename!(Path.join(extracted, base), Path.join(renamed, name))?
		$flat = $flat.append(Path.join(renamed, name))
	}
	Path.delete!(archive)?
	ar.args([archive_flags, Path.to_os_str(archive)].concat($flat.map(Path.to_os_str))).call!()
}

copy_zig_runtime! : Script.Command, Cmd.Command, Path, Path, Project.TargetSpec => Try({}, _)
copy_zig_runtime! = |zig, ar, directory, work, spec| {
	probe = Path.join(work, "${Project.Target.name(spec.target)}-runtime_probe.cpp")
	probe_src = if spec.target == Project.Target.X64Mingw {
		"#include <iostream>\n#include <stdexcept>\nint main() { try { throw 42; } catch (int n) { return n == 42 ? 0 : 1; } }\n"
	} else {
		"int main() { return 0; }\n"
	}
	Path.write_utf8!(probe, probe_src)?
	executable = Path.join(work, "${Project.Target.name(spec.target)}-runtime_probe")
	# Parallel builds of Zig 0.17.1 assign worker-dependent __anon_ names
	# in zigc and compiler_rt. Use build-exe for -j1 and a separate cache
	# because the runtime cache key omits the worker count.
	flags = match spec.target {
		# Static PIE selects musl's self-relocating startup and PIC runtimes.
		X64Musl => ["-fPIC", "-static", "-fPIE"]
		Arm64Mac => ["-fPIC"]
		X64Mingw => ["-mcpu=baseline"]
	}
	args = ["build-exe", "-j1", "-target", OsStr.from_str(spec.zig_target)].concat(flags).concat([
		"-O",
		"ReleaseFast",
		"-fstrip",
		"--verbose-link",
		Path.to_os_str(probe),
		"-lc++",
		"-lc",
		"--global-cache-dir",
		".test-cache/zig-runtime-j1",
		OsStr.from_str("-femit-bin=${Path.display(executable)}"),
	])
	output = capture_combined!(zig.cmd(args))?
	wanted = spec.input_names.keep_if(|name| name != "libhost.a" and name != "host.lib" and name != "libfuzzer.a" and name != "libfuzzer.lib" and !(spec.target == Project.Target.X64Mingw and windows_stub_libs.contains(name)))
	var $found = []
	for token in Str.split_on(output, " ") {
		clean = Script.trim(token)
		match wanted.find_first(|name| Script.ends_with(clean, "/${name}") or Script.ends_with(clean, "\\${name}")) {
			Ok(name) if !$found.contains(name) => {
				path = Path.utf8(clean)
				if Path.is_file!(path)? {
					copied = Path.join(directory, name)
					Path.copy!(path, copied)?
					if Script.ends_with(name, ".a") or Script.ends_with(name, ".lib") {
						flatten_archive!(ar, copied, work, "${Project.Target.name(spec.target)}-${name}")?
					}
					$found = $found.append(name)
				}
			}
			Ok(_) => {}
			Err(_) => {}
		}
	}
	missing = wanted.keep_if(|name| !$found.contains(name))
	if (missing.is_empty()) Ok({}) else Err(MissingZigRuntimeArtifacts(missing))
}

capture_combined! : Cmd.Command => Try(Str, _)
capture_combined! = |command| {
	output = command.stdout(Capture).stderr(Capture).run!().map_err(|err| CommandRunFailed(err))?
	match output.status {
		Exited(0) => Ok(Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes)))
		Exited(code) => Err(CommandExited(code))
		Signaled(signal) => Err(CommandSignaled(signal))
	}
}

## The host keeps its symbol table, so profiles name the platform's own
## functions (its allocator, its measurement code), and is still the same
## bytes wherever it is built. Its debug information would record where the
## sources, the caches and Zig's library are, and a random name in Zig's
## cache, so it is removed: `llvm-objcopy --strip-debug` drops the debug
## sections of every member and keeps the symbol table (Zig's own objcopy
## reads only ELF). A Mach-O object keeps the addresses its other sections
## had, which depend on the size of the debug sections, so Zig compiles in
## one fixed directory, `host_build_dir`, holding a copy of the sources and
## of Zig's library and the caches: the debug sections then have the same
## size wherever the build runs.
host_build_dir = "/tmp/roc-star-host-build"

build_host! : Path, Script.Command, Cmd.Command, Path, Project.TargetSpec, [Built(Path), NotNeeded] => Try({}, _)
build_host! = |root, zig, ar, work, spec, dashboard_wasm| {
	directory = Project.Target.dir(spec.target, root)
	Path.create_all!(directory)?
	host_name = if (spec.target == Project.Target.X64Mingw) "host.lib" else "libhost.a"
	host = Path.join(directory, host_name)
	fixed = Path.utf8(host_build_dir)
	if Path.exists!(fixed)? {
		Path.delete_all!(fixed)?
	}
	Path.create_all!(fixed)?
	Path.copy_dir!(Path.join(root, "src"), Path.join(fixed, "src"))?
	match dashboard_wasm {
		Built(packed) => Path.copy!(packed, Path.join(fixed, "src/perf/assets/app.wasm.gz"))?
		NotNeeded => {}
	}
	Path.copy_dir!(zig_lib_dir!(zig, work)?, Path.join(fixed, "zig-lib"))?
	raw = Path.join(fixed, host_name)
	target_flags = if (spec.target == Project.Target.X64Mingw) ["-mcpu=baseline"] else ["-fPIC"]
	# Run in the fixed directory: the debug information records the
	# working directory too. Use one worker here as well as in the runtime
	# probe because -fcompiler-rt adds its own copy of compiler_rt to the host.
	_ = zig.capture!(["build-lib", "-j1", "src/main.zig", "-target", OsStr.from_str(spec.zig_target)].concat(target_flags).concat(["-O", "ReleaseFast", "-fno-strip", OsStr.from_str("-femit-bin=${Path.display(raw)}"), "-fcompiler-rt", "-lc", "--zig-lib-dir", OsStr.from_str("${host_build_dir}/zig-lib"), "--cache-dir", OsStr.from_str("${host_build_dir}/cache"), "--global-cache-dir", OsStr.from_str("${host_build_dir}/global-cache")]), fixed, [])?
	sqlite = Path.join(fixed, "report_sqlite.o")
	_ = zig.capture!(["cc", "-target", OsStr.from_str(spec.zig_target)].concat(target_flags).concat(["-O2", "-g0", "-c", "src/sqlite/report_sqlite.c", "-o", Path.to_os_str(sqlite)]), fixed, [])?
	ar.args([archive_flags, Path.to_os_str(raw), Path.to_os_str(sqlite)]).call!()?
	if spec.target == Project.Target.Arm64Mac {
		stack = Path.join(work, "macos_sancov.o")
		zig.run!(["cc", "-target", OsStr.from_str(spec.zig_target)].concat(cxx_target_args(root, spec)).concat(["-O2", "-g0", "-c", Path.to_os_str(Path.join(Path.join(root, "src"), "macos_sancov.c")), "-o", Path.to_os_str(stack)]))?
		ar.args([archive_flags, Path.to_os_str(raw), Path.to_os_str(stack)]).call!()?
	}
	if spec.target == Project.Target.X64Mingw {
		windows_obj = Path.join(fixed, "windows.o")
		_ = zig.capture!(["cc", "-target", OsStr.from_str(spec.zig_target), "-mcpu=baseline", "-fms-extensions", "-O2", "-g0", "-c", "src/windows.c", "-o", Path.to_os_str(windows_obj)], fixed, [])?
		ar.args([archive_flags, Path.to_os_str(raw), Path.to_os_str(windows_obj)]).call!()?
	}
	flatten_archive!(ar, raw, work, "${Project.Target.name(spec.target)}-${host_name}")?
	strip_debug_sections!(ar, raw, work)?
	if Path.exists!(host)? {
		Path.delete!(host)?
	}
	Path.copy!(raw, host)?
	Path.delete_all!(fixed)
}

## Where Zig's standard library is, from `zig env`.
zig_lib_dir! : Script.Command, Path => Try(Path, _)
zig_lib_dir! = |zig, work| {
	env = Str.from_utf8_lossy(Script.run_capture!(zig.base, ["env"], work, [])?)
	after = Str.split_first(env, ".lib_dir = \"").map_err(|_| ZigEnvHasNoLibDir)?.after
	Ok(Path.utf8(Str.split_first(after, "\"").map_err(|_| ZigEnvHasNoLibDir)?.before))
}

## Remove the debug sections of every member of an archive, keeping the
## symbol table, and write the archive again in the same member order.
strip_debug_sections! : Cmd.Command, Path, Path => Try({}, _)
strip_debug_sections! = |ar, archive, work| {
	objcopy = Script.command("llvm-objcopy")
	members_dir = Path.join(work, "host-members")
	if Path.exists!(members_dir)? {
		Path.delete_all!(members_dir)?
	}
	Path.create_all!(members_dir)?
	listed = Str.from_utf8_lossy(Script.run_capture!(ar, ["t", Path.to_os_str(archive)], work, [])?)
	members = Str.split_on(listed, "\n").map(Script.trim).keep_if(|member| !member.is_empty())
	_ = Script.run_capture!(ar, ["x", Path.to_os_str(archive)], members_dir, [])?
	for member in members {
		object = Path.join(members_dir, member)
		stripped = Path.join(members_dir, "${member}.stripped")
		_ = objcopy.capture!(["--strip-debug", Path.to_os_str(object), Path.to_os_str(stripped)], members_dir, [])?
		Path.rename!(stripped, object)?
	}
	Path.delete!(archive)?
	ar.args([archive_flags, Path.to_os_str(archive)].concat(members.map(|member| Path.to_os_str(Path.join(members_dir, member))))).call!()
}
