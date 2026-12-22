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
import cli.Env
import cli.Monotonic
import cli.OsStr
import cli.Path
import cli.Sleep
import cli.Sqlite
import cli.Stdout
import weaver.Cli
import weaver.Opt
import src/Behaviours
import src/CliValues
import src/Project
import src/Script
import src/SuiteServer
import src/WeaverCli

## Check that each promise of tests/behaviours.json holds: build its programs
## once, and for each row prepare a folder, run the command, and compare what a
## user sees. A row that marks a known defect must fail; when it holds, the run
## fails until the mark is gone. Nothing is run a second time.
main! = |args| {
	options = match WeaverCli.parse!(cli_parser, args)? {
		Run(parsed) => parsed
		Exit => return Ok({})
	}
	root = Project.root!()?
	table = Behaviours.load!(root)?
	match Behaviours.problems(table) {
		[] => {}
		problems => return Err(BehavioursTable(problems))
	}
	share : List(Str)
	share = match options.share {
		Ok(file) => Json.parse(Path.read_utf8!(file)?)?
		Err(NoValue) => []
	}
	is_chosen = |row|
		if options.share != Err(NoValue) {
			share.contains(Behaviours.name(row))
		} else {
			options.selected.is_empty() or options.selected.contains(row.id) or options.selected.contains(Behaviours.name(row))
		}
	rows = table.rows.keep_if(is_chosen)
	if rows.is_empty() {
		return Err(NoSuchBehaviour(options.selected))
	}
	Env.with_temp_dir!(
		|temporary| {
			programs = match options.programs {
				Ok(given) => Path.absolute!(given)?
				Err(NoValue) => temporary
			}
			started = Monotonic.now!()
			result = match options.share {
				Ok(file) => {
					found = check_rows!(rows, root, programs, temporary)?
					Path.write_utf8!(file, Json.to_str(found))?
					return Ok({})
				}
				Err(NoValue) => {
					needed = table.programs.keep_if(|program| rows.any(|row| row.program == program.name))
					build!(needed, root, programs, U64.max(options.jobs, 1))?
					# What measures runs last, with nothing beside it.
					together = check_beside!(rows.keep_if(|row| !Behaviours.runs_alone(row)), programs, temporary, options.jobs)?
					combine([together, check_rows!(rows.keep_if(Behaviours.runs_alone), root, programs, temporary)?])
				}
			}
			if result.checked + result.skipped != rows.len() {
				return Err(RowsLost({ rows: rows.len(), checked: result.checked, skipped: result.skipped }))
			}
			took = Monotonic.elapsed!(started)
			if options.selected.is_empty() {
				untested = table.without_row.count_if(|entry| entry.untested != Err(Missing))
				Script.info!("NOTE", "${table.without_row.len().to_str()} promises have no row, and ${untested.to_str()} of them no test at all; `without_row` in tests/behaviours.json says why")?
				if Duration.to_millis(took) > table.budget_ms {
					Script.info!("SLOW", "the whole table is meant to take ${(table.budget_ms // 1000).to_str()} s at most. This machine may be slow; if yours is not, look for the slowest rows above")?
				}
			}
			Script.info!("TIME", "${result.checked.to_str()} rows checked and ${result.skipped.to_str()} skipped on this system, in ${seconds(took)}, builds included")?
			if (result.wrong.is_empty()) Script.pass!("The commands keep their promises.") else Err(PromisesNotKept(result.wrong))
		},
	)
}

Result : { wrong : List(Str), checked : U64, skipped : U64 }

combine : List(Result) -> Result
combine = |results| results.fold({ wrong: [], checked: 0, skipped: 0 }, |sum, one| { wrong: sum.wrong.concat(one.wrong), checked: sum.checked + one.checked, skipped: sum.skipped + one.skipped })

expect combine([{ wrong: ["a"], checked: 2, skipped: 0 }, { wrong: ["b"], checked: 1, skipped: 1 }]) == { wrong: ["a", "b"], checked: 3, skipped: 1 }

## Start the next item when one of the `limit` that run has ended, and give
## each output to `finish!`.
side_by_side! = |items, limit, start!, finish!| {
	var $waiting = items
	var $running = []
	while !$waiting.is_empty() or !$running.is_empty() {
		while $running.len() < limit and !$waiting.is_empty() {
			next = $waiting.first()?
			$waiting = $waiting.drop_first(1)
			$running = $running.append({ item: next, child: start!(next)?, since: Monotonic.now!() })
		}
		var $still = []
		for entry in $running {
			match entry.child.poll!()? {
				Running => {
					$still = $still.append(entry)
				}
				Finished(output) => finish!(entry.item, output, Monotonic.elapsed!(entry.since))?
			}
		}
		$running = $still
		Sleep.millis!(20)?
	}
	Ok({})
}

build! = |needed, root, programs, limit| {
	var $missing = []
	for program in needed {
		executable = Path.join(programs, "${program.name}.exe")
		if !Path.exists!(executable)? {
			$missing = $missing.append({ program, executable })
		}
	}
	compiler = Script.roc!()?
	side_by_side!(
		$missing,
		limit,
		|{ program, executable }| {
			arguments = ["build"].concat(program.options.map(OsStr.from_str)).concat([Path.to_os_str(Path.join(root, program.source)), OsStr.from_str("--output=${Path.display(executable)}")])
			compiler.cmd(arguments).stdout(Capture).stderr(Capture).manage_tree(Bool.True).spawn!()
		},
		|{ program, executable }, output, took|
			if output.status == Exited(0) and Path.exists!(executable)? {
				Script.info!("BUILD", "${program.name} (${seconds(took)})")
			} else {
				Err(BuildFailed(program.name, "${Str.from_utf8_lossy(output.stdout_bytes)}${Str.from_utf8_lossy(output.stderr_bytes)}"))
			},
	)
}

## Check the rows in `jobs` runs of this script, each with a share of them. A
## run writes its result over its share. A share that is still a list of names
## was not checked, and cannot be read as a result.
check_beside! = |rows, programs, temporary, jobs| {
	shares = Behaviours.shares(rows, jobs).map_with_index(|names, index| { names, file: Path.join(temporary, "share-${index.to_str()}.json") })
	for share in shares {
		Path.write_utf8!(share.file, Json.to_str(share.names))?
	}
	interpreter = if (Project.host_target!()? == X64Mingw) Script.roc!()? else Script.roc_stable!()?
	side_by_side!(
		shares,
		U64.max(shares.len(), 1),
		|share| interpreter.cmd(["scripts/test_behaviours.roc", "--programs=${Path.display(programs)}", "--share=${Path.display(share.file)}"].map(OsStr.from_str)).stdout(Capture).stderr(Capture).manage_tree(Bool.True).spawn!(),
		|_, output, _| {
			Stdout.write_bytes!(output.stdout_bytes)?
			if (output.status == Exited(0)) Ok({}) else Err(ShareFailed(Str.from_utf8_lossy(output.stderr_bytes)))
		},
	)?
	var $results = []
	for share in shares {
		result : Result
		result = Json.parse(Path.read_utf8!(share.file)?)?
		$results = $results.append(result)
	}
	Ok(combine($results))
}

## Check rows one after the other.
check_rows! = |rows, root, programs, temporary| {
	var $wrong = []
	var $checked = 0.U64
	var $skipped = 0.U64
	for row in rows {
		directory = Path.join(temporary, "row ${($checked + $skipped).to_str()}")
		Path.create_all!(directory)?
		name = Behaviours.name(row)
		match skipped!(row)? {
			Ok(reason) => {
				$skipped = $skipped + 1
				Script.info!("SKIP", "${name}: ${reason}")?
			}
			Err(Runs) => {
				$checked = $checked + 1
				row_started = Monotonic.now!()
				mismatches = check!(row, root, Path.join(programs, "${row.program}.exe"), directory)?
				elapsed = Monotonic.elapsed!(row_started)
				took = if (Duration.to_millis(elapsed) > row.budget_ms) "${seconds(elapsed)}, over its ${seconds(Duration.millis(row.budget_ms))}" else seconds(elapsed)
				match verdict(row, mismatches) {
					Holds => Script.pass!("${name} (${took})")?
					Known(defect) => Script.info!("KNOWN", "${name} (${took}): waits for ${defect}")?
					Wrong(why) => {
						$wrong = $wrong.append(name)
						Stdout.line!("FAIL ${name} (${took}): ${row.promise}\n  command: ${row.program} ${Str.join_with(row.run, " ")}\n  ${Str.join_with(why, "\n  ")}")?
					}
				}
			}
		}
	}
	Ok({ wrong: $wrong, checked: $checked, skipped: $skipped })
}

seconds = |duration| {
	tenths = Duration.to_millis(duration) // 100
	"${(tenths // 10).to_str()}.${(tenths % 10).to_str()} s"
}

skipped! = |row| {
	reason = match row.not_on {
		Ok({ windows, linux, macos }) => match Project.host_target!()? {
			X64Mingw => windows
			Arm64Mac => macos
			_ => linux
		}
		Err(Missing) => Err(Missing)
	}
	Ok(reason.map_err(|_| Runs))
}

## A known defect must show itself in the way that its mark describes, so that
## another failure does not hide behind it.
verdict = |row, mismatches|
	match row.known_defect {
		Ok({ waits_for, shows, .. }) =>
			if mismatches.is_empty() {
				Wrong(["this holds now: remove `known_defect` (${waits_for}) from the row"])
			} else if mismatches.any(|line| line.contains(shows)) {
				Known(waits_for)
			} else {
				Wrong(mismatches.append("the known defect shows itself as `${shows}`"))
			}
		Err(Missing) => if (mismatches.is_empty()) Holds else Wrong(mismatches)
	}

## Every way in which the command did something else than its row says.
check! = |row, root, executable, directory| {
	for step in row.setup ?? [] {
		match prepare!(step, root, executable, directory) {
			Ok({}) => {}
			# The program is under test here too, and the other rows still count.
			Err(PreparationFailed(arguments, status, printed)) => return Ok(["the setup `${Str.join_with(arguments, " ")}` ended with ${Str.inspect(status)}\n${printed}"])
			Err(err) => return Err(err)
		}
	}
	outcome = match row.requests {
		Ok(requests) => serve!(executable, row.run, directory, requests)?
		Err(Missing) => run!(executable, row.run, directory, row.event)?
	}
	var $wrong = outcome.wrong
	if outcome.status != Exited(row.exit) {
		$wrong = $wrong.append("ended with ${Str.inspect(outcome.status)}, not Exited(${row.exit.to_str()})")
	}
	for text in row.prints ?? [] {
		if !outcome.printed.contains(text) {
			$wrong = $wrong.append("does not print `${text}`")
		}
	}
	for text in row.not_prints ?? [] {
		if outcome.printed.contains(text) {
			$wrong = $wrong.append("prints `${text}`")
		}
	}
	for fact in row.state ?? [] {
		match recorded!(Path.join(directory, fact.db), fact.query) {
			Ok(found) => {
				if found != fact.is {
					$wrong = $wrong.append("${fact.query} gives ${Str.inspect(found)}, not ${Str.inspect(fact.is)}")
				}
			}
			Err(err) => {
				$wrong = $wrong.append("${fact.query} fails: ${Str.inspect(err)}")
			}
		}
	}
	for fact in row.files ?? [] {
		$wrong = $wrong.concat(file_problems!(fact, directory)?)
	}
	if ($wrong.is_empty()) Ok([]) else Ok($wrong.append("it printed:\n${outcome.printed}"))
}

file_problems! = |fact, directory| {
	path = Path.join(directory, fact.file)
	if !Path.exists!(path)? {
		return Ok(["${fact.file} is missing"])
	}
	bytes = Path.read_bytes!(path)?
	same = match fact.same_as {
		Ok(other) => bytes == Path.read_bytes!(Path.join(directory, other))?
		Err(Missing) => Bool.True
	}
	text = Str.from_utf8_lossy(bytes)
	exact = match fact.text {
		Ok(wanted) => bytes == wanted.to_utf8()
		Err(Missing) => Bool.True
	}
	holds = match fact.contains {
		Ok(part) => text.contains(part)
		Err(Missing) => Bool.True
	}
	size = bytes.len()
	if same and exact and holds and size >= (fact.at_least ?? 0) and size <= (fact.at_most ?? U64.highest) {
		Ok([])
	} else {
		Ok(["${fact.file} is not ${Str.inspect(fact)}: it has ${size.to_str()} bytes"])
	}
}

prepare! = |step, root, executable, directory|
	match step {
		{ write: Ok(name), .. } => {
			path = Path.join(directory, name)
			Path.create_all!(Path.parent(path)?)?
			Path.write_utf8!(path, Str.join_with(List.repeat(field(step.text, "text")?, step.times ?? 1), ""))
		}
		{ copy: Ok(name), .. } => Path.write_bytes!(Path.join(directory, field(step.to, "to")?), Path.read_bytes!(Path.join(directory, name))?)
		{ edit: Ok(name), .. } => {
			path = Path.join(directory, name)
			source = Path.read_utf8!(path)?
			changed = with_number(source, field(step.after, "after")?, field(step.number, "number")?)
			if (changed == source) Err(NothingToEdit(name, source)) else Path.write_utf8!(path, changed)
		}
		{ sql: Ok(name), .. } => {
			script = match step.file {
				Ok(file) => Path.read_utf8!(Path.join(root, file))?
				Err(Missing) => field(step.script, "script")?
			}
			db = Sqlite.open!(Path.join(directory, name), {})?
			db.execute_script!(script)?
			db.close!()
		}
		{ run: Ok(arguments), .. } => {
			outcome = run!(executable, arguments, directory, Err(Missing))?
			if (outcome.status == Exited(step.exit ?? 0)) Ok({}) else Err(PreparationFailed(arguments, outcome.status, outcome.printed))
		}
		_ => Err(UnknownStep(Str.inspect(step)))
	}

field = |value, name| value.map_err(|_| StepLacks(name))

## Replace the digits that follow each `after`.
with_number = |source, after, number| {
	parts = Str.split_on(source, after)
	digit = |byte| byte >= '0' and byte <= '9'
	rest = parts.drop_first(1).map(|part| "${number}${Str.from_utf8_lossy(drop_while(part.to_utf8(), digit))}")
	Str.join_with([parts.first() ?? ""].concat(rest), after)
}

drop_while = |bytes, test|
	match bytes {
		[first, .. as rest] if test(first) => drop_while(rest, test)
		_ => bytes
	}

expect with_number("a:12,b:3,a:4", "a:", "1") == "a:1,b:3,a:1"

## How long a command may stay silent before it counts as hanging. No row
## comes near it; it only keeps a hang from blocking the run.
silence = Duration.seconds(90)

## Run the program, and do what `event` says once its text has been printed.
run! = |executable, arguments, directory, event| {
	child = Cmd.new(Path.to_os_str(executable)).args(arguments.map(OsStr.from_str)).cwd(directory).stdout(Pipe).stderr(MergeWithStdout).manage_tree(Bool.True).spawn!()?
	var $printed = []
	var $waiting = event
	while Bool.True {
		match child.read!(silence) {
			Ok(Stdout(bytes)) | Ok(Stderr(bytes)) => {
				$printed = $printed.concat(bytes)
				match $waiting {
					Ok({ after, do }) if Str.from_utf8_lossy($printed).contains(after) => {
						$waiting = Err(Missing)
						if (do == "interrupt") interrupt!(child)? else kill_worker!(child)?
					}
					_ => {}
				}
			}
			Err(EndOfInput) => {
				output = child.wait!()?
				unmet = match $waiting {
					Ok({ after, .. }) => ["never printed `${after}`, so nothing was done to it"]
					Err(Missing) => []
				}
				return Ok({ status: output.status, printed: Str.from_utf8_lossy($printed), wrong: unmet })
			}
			Err(err) => {
				child.close!()?
				return Ok({ status: Exited(-1), printed: Str.from_utf8_lossy($printed), wrong: ["did not end: ${Str.inspect(err)}"] })
			}
		}
	}
}

interrupt! = |child| {
	_ = Cmd.new("kill").args(["-INT", OsStr.from_str(child.pid().to_str())]).run!()?
	Ok({})
}

## Kill the process that the program started for its current member. It may not
## have started yet.
kill_worker! = |child| {
	pid = child.pid().to_str()
	(program, arguments) = if Project.host_target!()? == X64Mingw {
		("powershell", ["-NoProfile", "-NonInteractive", "-Command", "$w = Get-CimInstance Win32_Process -Filter 'ParentProcessId=${pid}' | Where-Object Name -ne 'conhost.exe'; if (!$w) { exit 1 }; $w | ForEach-Object { Stop-Process -Force -Id $_.ProcessId }"])
	} else {
		("pkill", ["-KILL", "-P", pid])
	}
	var $tries = 0.U64
	while $tries < 50 {
		if Cmd.new(OsStr.from_str(program)).args(arguments.map(OsStr.from_str)).run!()?.status == Exited(0) {
			return Ok({})
		}
		$tries = $tries + 1
		Sleep.millis!(100)?
	}
	Err(NoWorkerToKill(pid))
}

## Start the report server and compare the status of each request.
serve! = |executable, arguments, directory, requests| {
	server = SuiteServer.start!(Path.to_os_str(executable), arguments.map(OsStr.from_str), directory)?
	var $wrong = []
	for request in requests {
		token = match request.token {
			"its own" => Ok(server.token)
			"none" => Err(NoToken)
			other => Ok(other)
		}
		match server.request_as!(token, request.host ?? "127.0.0.1:${server.port.to_str()}", request.path) {
			Ok(reply) => {
				if reply.status != request.status {
					$wrong = $wrong.append("${request.path} with token `${request.token}` gives ${reply.status.to_str()}, not ${request.status.to_str()}")
				}
			}
			Err(err) => {
				$wrong = $wrong.append("${request.path} with token `${request.token}` fails: ${Str.inspect(err)}")
			}
		}
	}
	server.stop!()?
	Ok({ status: Exited(0), printed: "", wrong: $wrong })
}

## The first column of each row that `query` returns.
recorded! = |path, query| {
	db = Sqlite.open!(path, { mode: ReadOnly })?
	values = db.query_all!(Sqlite.Query.new(query, []), Sqlite.Decoder.value(0))?
	db.close!()?
	Ok(
		values.map(
			|value| match value {
				Integer(number) => number.to_str()
				String(text) => text
				other => Str.inspect(other)
			},
		),
	)
}

cli_parser = Cli.assert_valid(
	Cli.finish(
		{
			programs: Opt.maybe({ short: "", long: "programs", help: "Use the programs in this directory, NAME.exe, and build those it lacks into it.", type: "path", parser: CliValues.path }),
			jobs: Opt.u64({ short: "j", long: "jobs", help: "Builds and rows to run side by side. A row that measures time or memory always runs alone. [default: 2]", default: Value(2) }),
			share: Opt.maybe({ short: "", long: "share", help: "For the runs that this script starts: check the rows named in this file.", type: "path", parser: CliValues.path }),
			selected: Opt.str_list({ short: "", long: "row", help: "Only this id or row; repeat for several." }),
		}.Cli,
		{ name: "test-behaviours", version: "development", authors: [], description: "Check the promises of tests/behaviours.json.", text_style: Plain },
	),
)
