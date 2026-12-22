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
##
## `--keep-recording` and `--keep-executable` use what an earlier run left
## there, to save time while working on the dashboard or on this test. Such a
## run says so at the start and at the end, and CI refuses it.
main! = |raw_args| {
	options = match WeaverCli.parse!(cli_parser, raw_args)? {
		Run(parsed) => parsed
		Exit => return Ok({})
	}
	root = Project.root!()?
	work = Path.join(root, ".test-cache/dashboard")
	kept = [("executable", options.keep_executable), ("recording", options.keep_recording)].keep_if(|(_, keep)| keep).map(|(name, _)| name)
	if !kept.is_empty() {
		if !Script.env_str_or!("CI", "")?.is_empty() {
			return Script.fail!("CI must build and record for itself: remove --keep-executable and --keep-recording")
		}
		Script.info!("KEPT", "the ${Str.join_with(kept, " and the ")} of an earlier run: this run does not check the current host")?
	}
	# The space and the letter outside ASCII are on purpose: offered commands
	# must quote the program's path.
	directory = Path.join(work, "my äpp")
	executable = Path.join(directory, program_name!("checks")?)
	recording = Path.join(work, "recording.sqlite")
	if options.keep_executable {
		Script.require_file!(executable)?
	}
	if options.keep_recording {
		Script.require_file!(recording)?
	}
	for path in (if (kept.is_empty()) [work] else [Path.join(work, "run"), Path.join(work, "report")]) {
		if Path.is_dir!(path)? {
			Path.delete_all!(path)?
		}
	}
	Path.create_all!(directory)?
	Path.copy_dir_with!(Path.join(root, "tests/dashboard"), directory, { symlinks: Follow, destination: Merge })?
	fixture = Path.join(directory, "checks.roc")
	match options.bundle {
		_ if options.keep_executable => set_platform!(fixture, "../../../platform/main.roc")?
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
	var $failed = []

	verifier = build_verifier!(root, work)?
	facts = if options.keep_recording {
		{ suite: Bool.True, recording: verify!(verifier, recording)? }
	} else {
		record!(directory, executable, recording, verifier)?
	}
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
		[] if !kept.is_empty() => Script.pass!("What was checked is right, but the ${Str.join_with(kept, " and the ")} came from an earlier run. Run again without the --keep options before you rely on it.")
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

## Record the suite and check the rows.
record! = |directory, executable, recording, verifier| {
	Script.info!("RUN", "every check of the fixture")?
	if Path.is_file!(recording)? {
		Path.delete!(recording)?
	}
	output = Script.command(Path.to_os_str(executable)).cmd(["suite", OsStr.from_str("--db=${Path.display(recording)}"), OsStr.from_str(DashboardOffers.search_time), "--timeout=60"]).cwd(directory).timeout(minutes(15)).run!()?
	# One profile stops at the crash it is given, so the suite ends with 2.
	suite = output.status == Exited(2)
	if !suite {
		Stdout.write_bytes!(output.stdout_bytes.concat(output.stderr_bytes))?
		Stdout.line!("FAIL suite: expected exit code 2, got ${Str.inspect(output.status)}")?
	}
	Script.require_file!(recording)?
	Ok({ suite, recording: verify!(verifier, recording)? })
}

verify! = |verifier, recording| {
	Script.info!("RUN", "the facts in the recording")?
	Ok(Script.exit_code!(Script.command(Path.to_os_str(verifier)).cmd([Path.to_os_str(recording)]))? == 0)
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

## Run one command of each shape, in each of its shells and from an empty
## directory of its own. Only the time of a search is added to its text. `tests/dashboard/browser.mjs` has checked that
## every command names a check, input or finding of the recording.
run_commands! = |work, offered| {
	commands = DashboardOffers.one_of_each_shape(offered)
	Script.info!("RUN", "${commands.len().to_str()} commands, one of each shape among the ${offered.len().to_str()} offered")?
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
			ended = run_once!(invocation)
			match DashboardOffers.expected_exit(command) {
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
	# A snippet that compiles can still not test what the page says it does.
	for run in DashboardOffers.runs {
		match snippets.find_first(|snippet| snippet.target == run.target) {
			Ok(snippet) => {
				text = DashboardOffers.filled_with([(run.target, run.function)], source, snippet)?
				Path.write_utf8!(Path.join(directory, "snippet.roc"), text)?
				output = roc.output!(["test", "snippet.roc"], directory)?
				if output.status != Exited(if (run.passes) 0 else 1) {
					$wrong = $wrong + 1
					Stdout.line!("FAIL ${snippet.page}: with ${run.function} this test should ${if (run.passes) "pass" else "fail"}:\n${snippet.text}\n${first_problem(output)}")?
				}
			}
			Err(_) => {
				$wrong = $wrong + 1
				Stdout.line!("FAIL ${run.target}: the dashboard offers no test for it")?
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
			keep_executable: Opt.flag({ short: "", long: "keep-executable", help: "For development: use the executable of an earlier run instead of building one." }),
			keep_recording: Opt.flag({ short: "", long: "keep-recording", help: "For development: use the recording of an earlier run instead of recording the suite." }),
			skip_browser: Opt.flag({ short: "", long: "skip-browser", help: "Check the recording and trace validation, and stop." }),
		}.Cli,
		{ name: "test-dashboard", version: "development", authors: [], description: "Record a suite with known failures and check the dashboard it gives.", text_style: Plain },
	),
)
