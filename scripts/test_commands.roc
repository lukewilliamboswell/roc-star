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

## Run one command of each shape that a suite recording offers, unchanged and
## from an empty directory, in each shell of this host.
main! = |_args| {
	zig = Script.command("zig")
	roc = Script.roc!()?
	target = Project.host_target!()?.spec().zig_target
	fixture = Path.utf8("tests/targets/fixtures/offeredCommands.roc")
	copy = Path.utf8("tests/targets/fixtures/offeredCommandsFixed.roc")
	Env.with_temp_dir!(
		|temporary| {
			echo = Path.join(temporary, "shell-commands.exe")
			zig.run!(["build-exe", "-target", OsStr.from_str(target), "--dep", "commands", "-Mroot=tests/native/shell_commands.zig", "-Mcommands=src/commands.zig", "-lc", OsStr.from_str("-femit-bin=${Path.display(echo)}")])?
			Script.command(Path.to_os_str(echo)).run!([])?
			broken = Path.join(temporary, "broken.exe")
			fixed = Path.join(temporary, "fixed.exe")
			plain = Path.join(temporary, "plain.exe")
			roc.run!(["build", "--debug", Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(plain)}")])?
			roc.run!(["build", "--fuzz", Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(broken)}")])?
			source = Path.read_utf8!(fixture)?
			Path.write_utf8!(copy, source.replace_each("broken = Bool.True", "broken = Bool.False"))?
			built = roc.run!(["build", "--fuzz", Path.to_os_str(copy), OsStr.from_str("--output=${Path.display(fixed)}")])
			Path.delete!(copy)?
			built?
			runner = Path.join(temporary, "offered-commands.exe")
			zig.run!(["build-exe", "-target", OsStr.from_str(target), "--dep", "recorded_commands", "--dep", "suite_advice", "-Mroot=tests/native/offered_commands.zig", "-cflags", "-O2", "--", "src/sqlite/report_sqlite.c", "-Isrc/sqlite", "-Mrecorded_commands=src/recorded_commands.zig", "-Msuite_advice=src/suite_advice.zig", "-lc", OsStr.from_str("-femit-bin=${Path.display(runner)}")])?
			Script.command(Path.to_os_str(runner)).run!([Path.to_os_str(broken), Path.to_os_str(fixed), roc.program, Path.to_os_str(fixture), Path.to_os_str(plain)])
		},
	)?
	Script.pass!("A command of every offered shape ran unchanged.")
}
