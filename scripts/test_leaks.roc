#!/usr/bin/env roc-stable
app [main!] {
	ansi: "https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	roc: "0.1.0",
}

import cli.Env
import cli.OsStr
import cli.Path
import src/Project
import src/Script

## The host reports an input that leaves something allocated. Link the host with
## an application that does so on purpose, and with one that does not, and run
## the commands that check it. Both ways into the host count what is live:
## `check` and `replay` run one input, and `raw` is libFuzzer's.
main! = |_args| {
	host = Project.host_target!()?
	spec = host.spec()
	target = OsStr.from_str(spec.zig_target)
	folder = "platform/targets/${Project.Target.name(host)}"
	# Zig brings its own C library, which the others in the list are parts of.
	inputs = spec.input_names.keep_if(|name| ["host.", "fuzzer.", "c++", "unwind."].any(|part| name.contains(part)))
	libraries = if (host == X64Mingw) ["-lws2_32", "-lpsapi", "-lshell32", "-luser32", "-ladvapi32", "-lbcrypt", "-lntdll", "-lc"] else ["-lc"]
	zig = Script.command("zig")
	Env.with_temp_dir!(
		|temporary| {
			object = Path.join(temporary, "leak.o")
			binary = Path.join(temporary, "leak.exe")
			zig.run!(["build-obj", "-target", target, OsStr.from_str("-femit-bin=${Path.display(object)}"), "--dep", "abi", "-Mroot=tests/native/planted_leak.zig", "-Mabi=src/roc_platform_abi.zig"])?
			zig.run!(["build-exe", "-target", target, OsStr.from_str("-femit-bin=${Path.display(binary)}"), Path.to_os_str(object)].concat(inputs.map(|name| OsStr.from_str("${folder}/${name}"))).concat(libraries))?
			Path.write_utf8!(Path.join(temporary, "input"), "a")?
			program = Script.command(Path.to_os_str(binary))
			for (name, leaks) in [("frees", ""), ("keeps", "allocation(s) with "), ("swaps", " more byte(s) stayed allocated after this input")] {
				for (arguments, code) in [(["check"], 1), (["replay", "input"], 1), (["raw", "-runs=5"], 77)] {
					expect_leak!(program, temporary, ["--target=${name}"].concat(arguments), leaks, code)?
				}
				# Without the check nothing is wrong with any of them.
				expect_leak!(program, temporary, ["--target=${name}", "check", "--no-detect-leaks"], "", 0)?
			}
			Ok({})
		},
	)?
	Script.pass!("The host reported what an input left allocated, and nothing else.")
}

## `leaks` is what the report must say, or empty when nothing leaked.
expect_leak! = |program, directory, arguments, leaks, code| {
	output = program.output!(arguments.map(OsStr.from_str), directory)?
	printed = Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes))
	wanted = if (leaks.is_empty()) 0 else code
	if output.status == Exited(wanted) and printed.contains("[roc-star leak]") != leaks.is_empty() and printed.contains(leaks) {
		Ok({})
	} else {
		Err(WrongAboutALeak({ arguments, leaks, status: output.status, printed }))
	}
}
