#!/usr/bin/env roc-stable
app [main!] {
	ansi: "https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
	arg_path: "https://github.com/roc-lang/path/releases/download/4.0.0/7YfABZPwJAXtLBY2vm8FqMyGAtNxncCJ65HdNKHFGNnE.tar.zst",
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	roc: "0.1.0",
	weaver: "https://github.com/lukewilliamboswell/weaver/releases/download/0.10.2/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.OsStr
import cli.Path
import cli.Stdout
import weaver.Cli
import weaver.Opt
import src/BundleServer
import src/CliValues
import src/DashboardOffers
import src/Project
import src/RocSource
import src/Script
import src/WeaverCli

## Record `tests/dashboard/checks.roc`, whose failures are known, and check
## everything a reader gets from the recording: the facts in it, the dashboard
## in a browser, and the commands and Roc snippets the dashboard offers.
##
## Every stage runs even when an earlier one fails, so one run lists all that
## is wrong. The recording, `findings.json` and the screenshots stay in
## `.test-cache/dashboard`.
main! = |raw_args| {
	options = match WeaverCli.parse!(cli_parser, raw_args)? {
		Run(parsed) => parsed
		Exit => return Ok({})
	}
	root = Project.root!()?
	work = Path.join(root, ".test-cache/dashboard")
	if Path.is_dir!(work)? {
		Path.delete_all!(work)?
	}
	# The space is on purpose: offered commands must quote the program's path.
	directory = Path.join(work, "my app")
	Path.create_all!(directory)?
	Path.copy_dir_with!(Path.join(root, "tests/dashboard"), directory, { symlinks: Follow, destination: Merge })?
	fixture = Path.join(directory, "checks.roc")
	match options.bundle {
		Ok(given) => {
			bundle = Path.absolute!(given)?
			Script.require_file!(bundle)?
			name = Path.filename(bundle).map_ok(Path.display).map_err(|_| InvalidBundlePath(Path.display(bundle)))?
			BundleServer.with!(
				name,
				Path.read_bytes!(bundle)?,
				|server| {
					set_platform!(fixture, server.url())?
					build!(directory, |child| server.serve_child!(child))
				},
			)?
		}
		Err(NoValue) => {
			set_platform!(fixture, "../../../platform/main.roc")?
			build!(directory, |child| child.wait!().map_err(|err| BuildWaitFailed(err)))?
		}
	}
	executable = Path.join(directory, program_name!("checks")?)
	recording = Path.join(work, "recording.sqlite")
	var $failed = []

	verifier = build_verifier!(root, work)?
	facts = record!(directory, executable, recording, verifier, 3)?
	if !facts.suite {
		$failed = $failed.append("suite")
	}
	if !facts.recording {
		$failed = $failed.append("recording")
	}
	if !validate!(directory, executable, recording)? {
		$failed = $failed.append("trace validation")
	}
	if !options.skip_browser {
		output = Path.join(work, "report")
		Path.create_all!(output)?
		Script.info!("RUN", "every page of the dashboard in Chrome")?
		chrome = match options.chrome {
			Ok(path) => [Path.to_os_str(path)]
			Err(NoValue) => []
		}
		args = [Path.to_os_str(Path.join(root, "tests/dashboard/browser.mjs")), Path.to_os_str(executable), Path.to_os_str(recording), Path.to_os_str(output)].concat(chrome)
		if Script.exit_code!(Script.command("node").cmd(args).timeout(minutes(20)))? != 0 {
			$failed = $failed.append("browser")
		}
		offered_path = Path.join(output, "offered.json")
		if Path.is_file!(offered_path)? {
			offered : { commands : List(DashboardOffers.Command), snippets : List(DashboardOffers.Snippet) }
			offered = Json.parse(Path.read_utf8!(offered_path)?)?
			if !run_commands!(work, offered.commands)? {
				$failed = $failed.append("commands")
			}
			if !check_snippets!(directory, fixture, offered.snippets)? {
				$failed = $failed.append("snippets")
			}
		}
	}
	match $failed {
		[] => Script.pass!("The recording, the dashboard and what it offers are right.")
		names => Script.fail!("these stages failed: ${Str.join_with(names, ", ")}. Their output and screenshots are in ${Path.display(work)}.")
	}
}

minutes = |count| Duration.seconds(count * 60)

program_name! = |name| Ok(if (Project.host_target!()? == Project.Target.X64Mingw) "${name}.exe" else name)

set_platform! = |fixture, location| Path.write_utf8!(fixture, RocSource.replace_platform(Path.read_utf8!(fixture)?, location)?)

build! = |directory, wait!| {
	Script.info!("RUN", "roc build tests/dashboard/checks.roc")?
	child = Script.roc!()?.spawn!(["build", "--fuzz", "--debug", "--opt=speed", "checks.roc", OsStr.from_str("--output=${program_name!("checks")?}")], directory)?
	output = wait!(child)?
	if output.status == Exited(0) {
		Ok({})
	} else {
		Stdout.write_bytes!(output.stdout_bytes.concat(output.stderr_bytes))?
		Script.fail!("the fixture does not build")
	}
}

## Compile the checks on the recording's rows.
build_verifier! = |root, work| {
	verifier = Path.join(work, program_name!("dashboard-artifact")?)
	target = Project.host_target!()?.spec().zig_target
	Script.command("zig").cmd(
		["build-exe", "-target", target, "--dep", "report_db", "-cflags", "-O2", "--", "src/sqlite/report_sqlite.c", "-Mroot=tests/native/dashboard_artifact.zig", "-Mreport_db=src/report_db.zig", "-lc", "-femit-bin=${Path.display(verifier)}"].map(OsStr.from_str),
	).cwd(root).call!()?
	Ok(verifier)
}

## Record the suite and check the rows. The verifier ends with 3 when the
## machine was too busy to time the workloads, and then the suite runs again.
record! = |directory, executable, recording, verifier, turns| {
	Script.info!("RUN", "every check of the fixture")?
	if Path.is_file!(recording)? {
		Path.delete!(recording)?
	}
	output = Script.command(Path.to_os_str(executable)).cmd(["suite", OsStr.from_str("--db=${Path.display(recording)}"), "--time=5", "--timeout=60"]).cwd(directory).timeout(minutes(15)).run!()?
	# One profile stops at the crash it is given, so the suite ends with 2.
	suite = output.status == Exited(2)
	if !suite {
		Stdout.write_bytes!(output.stdout_bytes.concat(output.stderr_bytes))?
		Stdout.line!("FAIL suite: expected exit code 2, got ${Str.inspect(output.status)}")?
	}
	Script.require_file!(recording)?
	Script.info!("RUN", "the facts in the recording")?
	code = Script.exit_code!(Script.command(Path.to_os_str(verifier)).cmd([Path.to_os_str(recording)]))?
	if code == 3 and turns > 1 {
		record!(directory, executable, recording, verifier, turns - 1)
	} else {
		Ok({ suite, recording: code == 0 })
	}
}

## The recorded steps of a worker that entered twice must be refused, naming
## the rule they break.
validate! = |directory, executable, recording| {
	Script.info!("RUN", "trace validation of a recording that breaks the model")?
	output = Script.command(Path.to_os_str(executable)).output!(["validate", Path.to_os_str(recording), "--query-file=lock_steps.sql", "--target=the recorded lock"], directory)?
	said = Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes))
	if output.status == Exited(1) and said.contains("at most one worker holds the lock") {
		Ok(Bool.True)
	} else {
		Stdout.line!("FAIL validate \"the recorded lock\": expected exit code 1 and the broken rule's name, got ${Str.inspect(output.status)}:\n${said}")?
		Ok(Bool.False)
	}
}

## Run each command unchanged, from an empty directory of its own.
run_commands! = |work, commands| {
	Script.info!("RUN", "${commands.len().to_str()} offered commands")?
	var $powershells = []
	for name in ["powershell", "pwsh"] {
		if Cmd.check_available!(name) {
			$powershells = $powershells.append(name)
		}
	}
	powershells = $powershells
	var $count = 0.U64
	var $wrong = 0.U64
	for command in commands {
		script = DashboardOffers.script(command)
		shells = DashboardOffers.shells(command, powershells)
		if shells.is_empty() {
			$wrong = $wrong + 1
			Stdout.line!("FAIL ${command.page}: a PowerShell command is offered and there is no PowerShell to run it")?
		}
		for shell in shells {
			$count = $count + 1
			# Short, because Windows limits how long a path may be.
			empty = Path.join(work, "run/${$count.to_str()}")
			Path.create_all!(empty)?
			file = Path.join(work, "run/${$count.to_str()}-${script.name}")
			Path.write_utf8!(file, script.source)?
			invocation = Script.command(OsStr.from_str(shell)).cmd(DashboardOffers.arguments(shell, Path.display(file)).map(OsStr.from_str)).cwd(empty).timeout(minutes(5))
			wanted_exit = DashboardOffers.expected_exit(command)
			var $ended = run_once!(invocation)
			var $left = DashboardOffers.attempts(command) - 1
			while $left > 0 and wanted_exit.map_ok(|code| $ended.code == Ok(code)) != Ok(Bool.True) {
				$ended = run_once!(invocation)
				$left = $left - 1
			}
			ended = $ended
			match wanted_exit {
				Ok(code) if ended.code == Ok(code) => {}
				wanted => {
					$wrong = $wrong + 1
					expected = match wanted {
						Ok(code) => "exit code ${code.to_str()}"
						Err(UnknownOutcome(what)) => "a known outcome, not ${what}"
					}
					Stdout.line!("FAIL ${command.page}: ${command.action} in ${shell}: expected ${expected}, got ${ended.about}\n  ${command.text}\n  ${ended.said}")?
				}
			}
		}
	}
	# Without this, a dashboard that offers nothing would pass.
	if $count == 0 {
		Stdout.line!("FAIL commands: the dashboard offers none")?
	}
	Ok($wrong == 0 and $count > 0)
}

## How a command ended. One that does not end in time is a failed command, and
## the rest still run.
run_once! = |invocation| match invocation.run!() {
	Ok(output) => {
		code: match output.status {
			Exited(number) => Ok(number)
			Signaled(_) => Err(NoExitCode)
		},
		about: Str.inspect(output.status),
		said: last_line(output),
	}
	Err(problem) => { code: Err(NoExitCode), about: Str.inspect(problem), said: "(it did not end by itself)" }
}

## The compiler's first complaint, without its explanation.
first_problem = |output| Str.join_with(Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes)).split_on("\n").map(Script.trim).keep_if(|line| !line.is_empty()).take_first(2), "\n")

last_line = |output| Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes)).split_on("\n").map(Script.trim).keep_if(|line| !line.is_empty()).last() ?? "(no output)"

## Paste each snippet into the fixture, with its placeholder filled in.
check_snippets! = |directory, fixture, snippets| {
	Script.info!("RUN", "${snippets.len().to_str()} offered Roc snippets")?
	source = Path.read_utf8!(fixture)?
	roc = Script.roc!()?
	var $wrong = 0.U64
	for snippet in snippets {
		match DashboardOffers.filled(source, snippet) {
			Ok(text) => {
				Path.write_utf8!(Path.join(directory, "snippet.roc"), text)?
				output = roc.output!(["check", "snippet.roc"], directory)?
				if output.status != Exited(0) {
					$wrong = $wrong + 1
					Stdout.line!("FAIL ${snippet.page}: this snippet does not compile:\n${snippet.text}\n${first_problem(output)}")?
				}
			}
			Err(problem) => {
				$wrong = $wrong + 1
				Stdout.line!("FAIL ${snippet.page}: ${Str.inspect(problem)}")?
			}
		}
	}
	if snippets.is_empty() {
		Stdout.line!("FAIL snippets: the dashboard offers none")?
	}
	Ok($wrong == 0 and !snippets.is_empty())
}

cli_parser = Cli.assert_valid(
	Cli.finish(
		{
			bundle: Opt.maybe({ short: "", long: "bundle", help: "Build the fixture against this platform bundle instead of the working tree.", type: "path", parser: CliValues.path }),
			chrome: Opt.maybe({ short: "", long: "chrome", help: "Chrome or Chromium to use. [default: $CHROME, or the usual places]", type: "path", parser: CliValues.path }),
			skip_browser: Opt.flag({ short: "", long: "skip-browser", help: "Check the recording and trace validation, and stop." }),
		}.Cli,
		{ name: "test-dashboard", version: "development", authors: [], description: "Record a suite with known failures and check the dashboard it gives.", text_style: Plain },
	),
)
