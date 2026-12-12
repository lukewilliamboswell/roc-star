import cli.Env
import cli.System
import cli.Path

## Repository layout and native target definitions.
Project := [].{
	Target := [Arm64Mac, X64Mingw, X64Musl].{
		parse = |target_name| match target_name {
			"x64musl" => Ok(Target.X64Musl)
			"arm64mac" => Ok(Target.Arm64Mac)
			"x64mingw" => Ok(Target.X64Mingw)
			_ => Err(UnknownTarget(target_name))
		}

		name = |self| match self {
			X64Musl => "x64musl"
			Arm64Mac => "arm64mac"
			X64Mingw => "x64mingw"
		}

		spec = |self| match self {
			X64Musl => TargetSpec.{
				target: self,
				zig_target: "x86_64-linux-musl",
				input_names: ["rcrt1.o", "libhost.a", "libfuzzer.a", "libc++.a", "libc++abi.a", "libunwind.a", "libc.a", "libzigc.a", "libcompiler_rt.a"],
				include_fuzzer_interceptors: Bool.False,
			}
			Arm64Mac => TargetSpec.{
				target: self,
				zig_target: "aarch64-macos.11.0",
				input_names: ["libhost.a", "libfuzzer.a", "libc++abi.a", "libc++.a", "libcompiler_rt.a"],
				include_fuzzer_interceptors: Bool.True,
			}
			X64Mingw => TargetSpec.{
				target: self,
				zig_target: "x86_64-windows-gnu",
				input_names: ["crt2.obj", "host.lib", "libfuzzer.lib", "c++.lib", "c++abi.lib", "unwind.lib", "libmingw32.lib", "zigc.lib", "compiler_rt.lib", "api-ms-win-crt-conio-l1-1-0.lib", "api-ms-win-crt-convert-l1-1-0.lib", "api-ms-win-crt-environment-l1-1-0.lib", "api-ms-win-crt-filesystem-l1-1-0.lib", "api-ms-win-crt-heap-l1-1-0.lib", "api-ms-win-crt-locale-l1-1-0.lib", "api-ms-win-crt-math-l1-1-0.lib", "api-ms-win-crt-multibyte-l1-1-0.lib", "api-ms-win-crt-private-l1-1-0.lib", "api-ms-win-crt-process-l1-1-0.lib", "api-ms-win-crt-runtime-l1-1-0.lib", "api-ms-win-crt-stdio-l1-1-0.lib", "api-ms-win-crt-string-l1-1-0.lib", "api-ms-win-crt-time-l1-1-0.lib", "api-ms-win-crt-utility-l1-1-0.lib", "advapi32.lib", "bcrypt.lib", "kernel32.lib", "ntdll.lib", "psapi.lib", "shell32.lib", "user32.lib", "ws2_32.lib"],
				include_fuzzer_interceptors: Bool.False,
			}
		}

		dir = |self, root| Path.join(
			Path.join(Path.join(root, "platform"), "targets"),
			match self {
				X64Musl => "x64musl"
				Arm64Mac => "arm64mac"
				X64Mingw => "x64mingw"
			},
		)

		is_eq = |left, right| left.name() == right.name()
	}

	TargetSpec := {
		target : Target,
		zig_target : Str,
		input_names : List(Str),
		include_fuzzer_interceptors : Bool,
	}.{}

	root! : () => Try(Path, _)
	root! = || {
		root = Env.cwd!()?
		if Path.is_file!(Path.join(root, "platform/main.roc"))? and Path.is_dir!(Path.join(root, "examples"))? {
			Ok(root)
		} else {
			Err(NotRepositoryRoot(Path.display(root)))
		}
	}

	all_targets : List(Target)
	all_targets = [Target.X64Musl, Target.Arm64Mac, Target.X64Mingw]
	all_known_targets : List(Target)
	all_known_targets = all_targets
	public_modules = ["Arbitrary", "Bench", "Fuzz", "Health", "Model", "Solve", "Star", "Target"]
	target_specs = all_targets.map(|target| target.spec())

	host_target! : () => Try(Target, _)
	host_target! = || {
		host = System.target!()
		match (host.os(), host.arch()) {
			(Linux(_), X64) => Ok(Target.X64Musl)
			(MacOS(_), Arm64) => Ok(Target.Arm64Mac)
			(Windows(_), X64) => Ok(Target.X64Mingw)
			_ => Err(UnsupportedHost)
		}
	}

	library_names = |spec| spec.input_names.keep_if(|name| name != "libhost.a" and name != "host.lib")
}

## Target.parse decodes known target names.
expect match Project.Target.parse("x64musl") {
	Ok(target) => target.name() == "x64musl"
	Err(_) => Bool.False
}

## Target.parse decodes the Windows x64 MinGW target name.
expect match Project.Target.parse("x64mingw") {
	Ok(target) => target.name() == "x64mingw"
	Err(_) => Bool.False
}

## Target.parse rejects unsupported target names.
expect Project.Target.parse("windows") |> Try.is_err

## Distinct Project.Target variants compare unequal.
expect Project.Target.(X64Musl) != Project.Target.(Arm64Mac)
