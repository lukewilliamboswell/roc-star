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

fixtures = "tests/targets/fixtures"

## Run the commands that roc-star offers, unchanged, in each shell of this host:
## the rows of ten recordings, and what the reports and the console offer after
## each kind of result. First compare the list of the places that offer one with
## the source, since that needs no Roc build.
## Takes a little over two minutes on Windows, where two shells run at once.
main! = |_args| {
	zig = Script.command("zig")
	roc = Script.roc!()?
	target = Project.host_target!()?.spec().zig_target
	Env.with_temp_dir!(
		|temporary| {
			runner = Path.join(temporary, "offered-commands.exe")
			zig.run!(["build-exe", "-target", OsStr.from_str(target), "--dep", "recorded_commands", "--dep", "suite_advice", "-Mroot=tests/native/offered_commands.zig", "-cflags", "-O2", "--", "src/sqlite/report_sqlite.c", "-Isrc/sqlite", "-Mrecorded_commands=src/recorded_commands.zig", "-Msuite_advice=src/suite_advice.zig", "-lc", OsStr.from_str("-femit-bin=${Path.display(runner)}")])?
			Script.command(Path.to_os_str(runner)).run!(["sites"])?
			echo = Path.join(temporary, "shell-commands.exe")
			zig.run!(["build-exe", "-target", OsStr.from_str(target), "--dep", "commands", "-Mroot=tests/native/shell_commands.zig", "-Mcommands=src/commands.zig", "-lc", OsStr.from_str("-femit-bin=${Path.display(echo)}")])?
			Script.command(Path.to_os_str(echo)).run!([])?
			(bugs, no_bugs) = with_and_without_bugs!(roc, temporary, "offeredCommands", "--fuzz")?
			(models, no_model_bugs) = with_and_without_bugs!(roc, temporary, "offeredModels", "--opt=dev")?
			# A --fuzz build does not judge a limit on time.
			(benchmarks, no_benchmark_bugs) = with_and_without_bugs!(roc, temporary, "onlyBenchmarks", "--debug")?
			offers = Path.join(temporary, "offers.exe")
			roc.run!(["build", "--fuzz", "--debug", OsStr.from_str("${fixtures}/everyOffer.roc"), OsStr.from_str("--output=${Path.display(offers)}")])?
			programs = [bugs, no_bugs, models, no_model_bugs, benchmarks, no_benchmark_bugs, offers]
			Script.command(Path.to_os_str(runner)).run!(["shells"].concat(programs.map(Path.to_os_str)).append(roc.program))
		},
	)?
	Script.pass!("The offered commands ran unchanged.")
}

## Build a fixture as it is, and once more with its `broken` false.
with_and_without_bugs! = |roc, folder, name, option| {
	source = Path.utf8("${fixtures}/${name}.roc")
	copy = Path.utf8("${fixtures}/${name}Fixed.roc")
	broken = Path.join(folder, "${name}.exe")
	fixed = Path.join(folder, "${name}Fixed.exe")
	roc.run!(["build", option, Path.to_os_str(source), OsStr.from_str("--output=${Path.display(broken)}")])?
	Path.write_utf8!(copy, Path.read_utf8!(source)?.replace_each("broken = Bool.True", "broken = Bool.False"))?
	built = roc.run!(["build", option, Path.to_os_str(copy), OsStr.from_str("--output=${Path.display(fixed)}")])
	Path.delete!(copy)?
	built?
	Ok((broken, fixed))
}
