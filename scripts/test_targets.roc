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
import src/CliValues
import src/Files
import src/Project
import src/Report
import src/RocSource
import src/Script
import src/SkipNotes
import src/SuiteServer
import src/TargetSuites
import src/WeaverCli

Operation : [All, Bench, Build, Check, Fuzz, Proofs, Reports, Seed, Serve, Test, Verdicts]

RawCase : { expected_failure : Bool, name : Str, path : Str, seed_hex : Str, skip_fuzz : Bool, skip_seed : Bool }

AllocationStats : { allocs : U64, reallocs : U64, deallocs : U64, requested_bytes : U64, entry_live_allocs : U64, entry_live_bytes : U64, exit_live_allocs : U64, exit_live_bytes : U64, peak_live_bytes : U64 }

Observation : { id : U64, parent_id : U64, name : Str, occurrence : U64, complete : Bool, stats : AllocationStats }

TestCase := { expected_failure : Bool, name : Str, path : Path, seed : List(U8), skip_fuzz : Bool, skip_seed : Bool }.{}

PlatformUrl :: Str.{
	parse = |value| {
		remainder = if Script.starts_with(value, "http://") {
			value.to_utf8().drop_first(7)
		} else if Script.starts_with(value, "https://") {
			value.to_utf8().drop_first(8)
		} else {
			return Err(InvalidPlatformUrl(value))
		}
		authority = Str.from_utf8_lossy(remainder).split_on("/").first().map_err(|_| InvalidPlatformUrl(value))?
		if authority.is_empty() or value.contains(" ") {
			Err(InvalidPlatformUrl(value))
		} else {
			Ok(PlatformUrl.(value))
		}
	}

	to_str = |PlatformUrl.(value)| value
}

main! = |raw_args| {
	cli_options = match WeaverCli.parse!(cli_parser, raw_args)? {
		Run(parsed) => parsed
		Exit => return Ok({})
	}
	suite_root = Path.absolute!(cli_options.suite_root)?
	inventory = load_inventory!(Path.join(suite_root, "tests/targets.json"))?
	selected = select_targets(cli_options.selected, cli_options.path_prefixes, inventory)?
	notes = SkipNotes.load!(Path.join(suite_root, "tests/targets.json"))?
	suites = TargetSuites.load!(Path.join(suite_root, "tests/targets.json"))?
	outcomes = load_outcomes!(Path.join(suite_root, "tests/targets.json"), inventory, suites)?
	settings = { suites, outcomes, max_total_time: cli_options.max_total_time, verbose: cli_options.verbose, campaign: cli_options.campaign_dir }
	roc = Script.roc!()?
	operation = cli_options.operation
	started = Monotonic.now!()
	Env.with_temp_dir!(
		|work| {
			root = match cli_options.platform_url {
				Ok(url) => {
					prepare_platform_tests!(work, url.to_str(), suite_root)?
					work
				}
				Err(NoValue) => suite_root
			}
			cases = selected.map(|item| rebase(item, Path.join(root, Path.display(item.path))))
			whole = operation == All and cli_options.selected.is_empty() and cli_options.path_prefixes.is_empty()
			steps = if [Bench, Proofs, Reports, Serve, Verdicts].contains(operation) {
				[timed!("repository", operation_name(operation), || repository_step!(operation, settings.verbose, roc, root, work))]
			} else if cases.len() == 1 and !whole {
				run_operation!(operation, settings, roc, cases, notes, work)
			} else {
				moved = if (whole) load_elsewhere!(Path.join(suite_root, "tests/targets.json"), inventory)? else []
				reasons = moved.fold([], |found, entry| if (found.contains(entry.because)) found else found.append(entry.because))
				for because in reasons {
					names = moved.keep_if(|entry| entry.because == because).map(|entry| entry.name)
					Script.info!("NOTE", "only `roc test` for ${Str.join_with(names, ", ")}: ${because}")?
				}
				# These check the repository, whose files are at known places. An
				# unpacked examples archive has its own layout, which may be an
				# older one, and `release.json` at its root says that it is one.
				archive = Path.is_file!(Path.join(suite_root, "release.json"))?
				if whole and archive {
					Script.info!("SKIP", "Suite report and benchmark checks belong to the repository, not to an examples archive")?
				}
				(beside, alone) = if (whole and !archive) ([Verdicts, Proofs], [Reports, Bench]) else ([], [])
				repository = |name| { name, arguments: ["--operation=${name}"] }
				case = |item| {
					own = if (moved.any(|entry| entry.name == item.name)) Test else operation
					{ name: item.name, arguments: ["--operation=${operation_name(own)}", "--target=${item.name}"] }
				}
				shared = ["--suite-root=${Path.display(root)}", "--max-total-time=${settings.max_total_time.to_str()}"].concat(if (settings.verbose) ["--verbose"] else []).concat(
					match settings.campaign {
						Ok(directory) => ["--campaign-dir=${Path.display(Path.absolute!(directory)?)}"]
						Err(NoValue) => []
					},
				)
				jobs = beside.map(operation_name).map(repository).concat(cases.map(case))
				together = run_jobs!(jobs, U64.max(cli_options.jobs, 1), shared, settings.verbose, work)?
				# Another program beside it would change what a clock says.
				together.concat(run_jobs!(alone.map(operation_name).map(repository), 1, shared, settings.verbose, work)?)
			}
			finish!(steps, started, cli_options.steps)
		},
	)
}

operation_name = |operation|
	match operation {
		All => "all"
		Bench => "bench"
		Build => "build"
		Check => "check"
		Fuzz => "fuzz"
		Proofs => "proofs"
		Reports => "reports"
		Seed => "seed"
		Serve => "serve"
		Test => "test"
		Verdicts => "verdicts"
	}

## Checks of the repository that belong to no case of the inventory.
repository_step! = |operation, verbose, roc, root, work| {
	fixture! = |name| repository_file!(root, name)
	match operation {
		Verdicts => verdict_step!(verbose, roc, root, work)
		Proofs => solve_verdicts_step!(verbose, roc, fixture!("tests/targets/fixtures/solveVerdicts.roc")?, work)
		Reports => {
			_ = fixture!("tests/targets/fixtures/findings/main.roc")?
			suite_report_step!(verbose, roc, fixture!("tests/targets/fixtures/suiteVerification.roc")?, Path.join(root, "tests/targets/fixtures/findings"), work)?
			measure_twice_step!(Path.join(work, "suite-report/plain"), work)?
			killed_suite_step!(Path.join(work, "suite-report/findings"), work)
		}
		Serve => {
			binary = Path.join(work, "suite")
			run_quiet!(verbose, roc, ["build", Path.to_os_str(fixture!("tests/targets/fixtures/suiteVerification.roc")?), OsStr.from_str("--output=${Path.display(binary)}")], 0)?
			measure_twice_step!(binary, work)?
			slow = Path.join(work, "findings")
			run_quiet!(verbose, roc, ["build", "--debug", Path.to_os_str(fixture!("tests/targets/fixtures/findings/main.roc")?), OsStr.from_str("--output=${Path.display(slow)}")], 0)?
			killed_suite_step!(slow, work)
		}
		Bench => {
			bench_step!(verbose, roc, fixture!("examples/dedupeContacts/main.roc")?, work)?
			bench_seed_crash_step!(verbose, roc, fixture!("tests/targets/fixtures/benchSeedCrash.roc")?, work)?
			bench_growth_step!(verbose, roc, fixture!("tests/targets/fixtures/benchGrowth.roc")?, work)?
			profile_limits_step!(verbose, roc, fixture!("tests/targets/fixtures/profileLimits.roc")?, work)
		}
		_ => Err(StepFailed("not a check of the repository"))
	}
}

## Run this script once for each job, at most `limit` at a time, and return the
## steps that each one took.
run_jobs! = |jobs, limit, shared, verbose, work| {
	colored = Report.color!()
	interpreter = if (Project.host_target!()? == X64Mingw) Script.roc!()? else Script.roc_stable!()?
	var $waiting = jobs.map_with_index(|job, index| { job, file: Path.join(work, "${job.name}-${index.to_str()}-steps.json") })
	var $running = []
	var $steps = []
	var $done = 0.U64
	while !$waiting.is_empty() or !$running.is_empty() {
		while $running.len() < limit and !$waiting.is_empty() {
			next = $waiting.first()?
			$waiting = $waiting.drop_first(1)
			arguments = ["scripts/test_targets.roc", "--steps=${Path.display(next.file)}"].concat(next.job.arguments).concat(shared)
			child = interpreter.cmd(arguments.map(OsStr.from_str)).stdout(Capture).stderr(Capture).manage_tree(Bool.True).spawn!().map_err(|err| CommandSpawnFailed(err))?
			$running = $running.append({ next, child })
		}
		var $still = []
		for entry in $running {
			match entry.child.poll!()? {
				Running => {
					$still = $still.append(entry)
				}
				Finished(output) => {
					$done = $done + 1
					steps = job_steps!(entry.next, output)?
					for step in steps {
						Stdout.line!(Report.line($done, jobs.len(), step, colored))?
					}
					if verbose {
						Stdout.write_bytes!(output.stdout_bytes)?
					}
					$steps = $steps.concat(steps)
				}
			}
		}
		$running = $still
		Sleep.millis!(20)?
	}
	Ok($steps)
}

## The steps that a job recorded. A job that ended without them did not do what
## it was asked, whatever its exit status is.
job_steps! = |{ job, file }, output| {
	if !Path.is_file!(file)? {
		return Ok([{ stage: "start", name: job.name, outcome: Fail("this job recorded no steps\n${tail(output)}"), millis: 0 }])
	}
	recorded : List(RecordedStep)
	recorded = Json.parse(Path.read_utf8!(file)?)?
	steps = recorded.map(from_recorded)
	failed = steps.any(|step| is_fail(step.outcome))
	if steps.is_empty() or failed == (output.status == Exited(0)) {
		return Ok(steps.append({ stage: "end", name: job.name, outcome: Fail("this job ended with ${Str.inspect(output.status)} after ${steps.len().to_str()} steps\n${tail(output)}"), millis: 0 }))
	}
	Ok(steps)
}

RecordedStep : { stage : Str, name : Str, result : Str, detail : Str, millis : U64 }

to_recorded = |step| {
	(result, detail) = match step.outcome {
		Pass => ("pass", "")
		Fail(text) => ("fail", text)
		Skip(text) => ("skip", text)
	}
	{ stage: step.stage, name: step.name, result, detail, millis: step.millis }
}

from_recorded = |step| {
	outcome = match step.result {
		"pass" => Pass
		"skip" => Skip(step.detail)
		_ => Fail(step.detail)
	}
	{ stage: step.stage, name: step.name, outcome, millis: step.millis }
}

## A result that is not known is a failure.
expect from_recorded({ stage: "build", name: "a", result: "", detail: "", millis: 1 }).outcome == Fail("")

expect [Pass, Fail("why"), Skip("later")].all(|outcome| from_recorded(to_recorded({ stage: "build", name: "a", outcome, millis: 1 })).outcome == outcome)

## Print the summary, or leave the steps for the run that started this one.
finish! = |steps, started, file| {
	match file {
		Ok(path) => Path.write_utf8!(path, Json.to_str(steps.map(to_recorded)))?
		Err(NoValue) =>
			for text in Report.summary(steps, Duration.to_millis(Monotonic.elapsed!(started)), Report.color!()) {
				Stdout.line!(text)?
			}
	}
	failed = steps.keep_if(|step| is_fail(step.outcome))
	if (failed.is_empty()) Ok({}) else Err(TargetsFailed(failed.map(|step| "${step.stage} ${step.name}")))
}

## Do one step and time it.
timed! = |stage, name, step!| {
	started = Monotonic.now!()
	result = step!()
	millis = Duration.to_millis(Monotonic.elapsed!(started))
	outcome = match result {
		Ok({}) => Pass
		Err(StepFailed(detail)) => Fail(detail)
		Err(other) => Fail(Str.inspect(other))
	}
	{ stage, name, outcome, millis }
}

## Cases that another check already runs, or that search for faults in Roc more
## than in roc-star. A whole run only tests them.
load_elsewhere! = |path, cases| {
	source = Path.read_utf8!(path)?
	if !source.contains("\"elsewhere\"") {
		return Ok([])
	}
	inventory : { elsewhere : List({ name : Str, because : Str }) }
	inventory = Json.parse(source).map_err(|err| InvalidElsewhere(err))?
	for entry in inventory.elsewhere {
		if entry.because.is_empty() or !cases.any(|item| item.name == entry.name) {
			return Err(InvalidElsewhereEntry(entry.name))
		}
	}
	Ok(inventory.elsewhere)
}

cli_parser = Cli.assert_valid(
	Cli.finish(
		{
			suite_root: Opt.single({ short: "", long: "suite-root", help: "Root containing examples and tests/targets.json. [default: .]", type: "path", parser: CliValues.path, default: Value(Path.utf8(".")) }),
			max_total_time: Opt.u64({ short: "", long: "max-total-time", help: "Seconds allocated to each fuzz target. [default: 5]", default: Value(5) }),
			operation: Opt.single({ short: "", long: "operation", help: "One of check, test, build, seed, fuzz, serve, bench, verdicts, proofs, reports, or all. [default: all]", type: "operation", default: Value(All), parser: parse_operation }),
			platform_url: Opt.maybe({ short: "", long: "platform-url", help: "Rewrite copied examples to use this platform bundle URL.", type: "url", parser: parse_url }),
			selected: Opt.str_list({ short: "", long: "target", help: "Target name to run; repeat for multiple targets." }),
			path_prefixes: Opt.str_list({ short: "", long: "path-prefix", help: "Run only the targets whose path starts with this prefix, such as examples/; repeat for several. A prefix that no target has is an error." }),
			verbose: Opt.flag({ short: "v", long: "verbose", help: "Print commands and runner statistics." }),
			jobs: Opt.u64({ short: "j", long: "jobs", help: "Cases to run side by side. What measures time always runs alone. [default: 2]", default: Value(2) }),
			steps: Opt.maybe({ short: "", long: "steps", help: "Write the steps to this file as JSON and print no summary. A run of several cases starts itself with it, once for each case.", type: "path", parser: CliValues.path }),
			campaign_dir: Opt.maybe({ short: "", long: "campaign-dir", help: "Keep each fuzz target's corpus in DIR/corpus/NAME and its failures in DIR/failures/NAME across runs, and fuzz every target before reporting the ones that failed.", type: "path", parser: CliValues.path }),
		}.Cli,
		{
			name: "test-targets",
			version: "development",
			authors: [],
			description: "Check, test, build, or fuzz the repository target inventory.",
			text_style: Plain,
		},
	),
)

parse_operation : _ -> Try(Operation, [InvalidNumStr, InvalidValue(Str), InvalidUtf8])
parse_operation = |argument| CliValues.parse(argument, operation_from_str, "expected check, test, build, seed, fuzz, serve, bench, verdicts, proofs, reports, or all")

operation_from_str = |value|
	match value {
		"all" => Ok(All)
		"build" => Ok(Build)
		"check" => Ok(Check)
		"fuzz" => Ok(Fuzz)
		"proofs" => Ok(Proofs)
		"reports" => Ok(Reports)
		"seed" => Ok(Seed)
		"serve" => Ok(Serve)
		"bench" => Ok(Bench)
		"test" => Ok(Test)
		"verdicts" => Ok(Verdicts)
		other => Err(UnknownOperation(other))
	}

parse_url : _ -> Try(PlatformUrl, [InvalidNumStr, InvalidValue(Str), InvalidUtf8])
parse_url = |argument| CliValues.parse(argument, PlatformUrl.parse, "expected an absolute HTTP or HTTPS URL")

## The report a stage must produce: its outcome and its goals status.
Expected : { outcome : Str, goals : Str }

## Cases and suite members (`case/member`) whose `check` and campaign must end
## a stated way. Without an entry a case is judged by `expected_failure` and
## exit status alone.
Outcome : { target : Str, check : Expected, fuzz : Expected }

load_outcomes! = |path, cases, suites| {
	source = Path.read_utf8!(path)?
	if !source.contains("\"outcomes\"") {
		return Ok([])
	}
	inventory : { outcomes : List(Outcome) }
	inventory = Json.parse(source).map_err(|err| InvalidExpectedOutcomes(err))?
	var $targets = []
	for entry in inventory.outcomes {
		known = match Str.split_on(entry.target, "/") {
			[name] => cases.any(|item| item.name == name)
			[name, member] => TargetSuites.members(suites, name).any(|candidate| candidate.name == member)
			_ => Bool.False
		}
		if !known or $targets.contains(entry.target) or !valid_expected(entry.check) or !valid_expected(entry.fuzz) {
			return Err(InvalidExpectedOutcome(entry.target))
		}
		$targets = $targets.append(entry.target)
	}
	Ok(inventory.outcomes)
}

valid_expected = |expected| ["passed", "finding", "inconclusive"].contains(expected.outcome) and ["reached", "unreached", "none_declared"].contains(expected.goals)

## The entry for a case or suite member, if it has one.
expected_for = |outcomes, target|
	match outcomes.keep_if(|entry| entry.target == target) {
		[entry] => Ok(entry)
		_ => Err(NoExpectedOutcome)
	}

## The exit status a supervised command gives for an outcome.
outcome_code : Str -> I32
outcome_code = |outcome| if (outcome == "passed") 0 else 1

## A report ended as its entry says it must.
require_report! = |report_path, expected| {
	report : { outcome : Str, goals : { status : Str } }
	report = Json.parse(Path.read_utf8!(report_path)?)?
	if report.outcome != expected.outcome or report.goals.status != expected.goals {
		return Err(StepFailed("expected ${expected.outcome} with goals ${expected.goals}; the report says ${report.outcome} with goals ${report.goals.status}"))
	}
	Ok({})
}

load_inventory! = |path| {
	raw : { cases : List(RawCase) }
	raw = Json.parse(Path.read_utf8!(path)?).map_err(|err| InvalidTestInventory(Path.display(path), err))?
	var $cases = []
	var $names = []
	for item in raw.cases {
		if $names.contains(item.name) {
			return Err(DuplicateTestTarget(item.name))
		}
		$names = $names.append(item.name)
		$cases = $cases.append(
			TestCase.{
				expected_failure: item.expected_failure,
				name: item.name,
				path: Path.utf8(item.path),
				seed: decode_hex(item.seed_hex)?,
				skip_fuzz: item.skip_fuzz,
				skip_seed: item.skip_seed,
			},
		)
	}
	Ok($cases)
}

select_targets = |requested, prefixes, available| {
	for name in requested {
		if !available.any(|item| item.name == name) {
			return Err(UnknownTestTarget(name))
		}
	}
	named = if (requested.is_empty()) available else available.keep_if(|item| requested.contains(item.name))
	if prefixes.is_empty() {
		return Ok(named)
	}
	under = |item, start| Script.starts_with(Path.display(item.path), start)
	# A prefix left behind by a move must not quietly select nothing.
	for start in prefixes {
		if !named.any(|item| under(item, start)) {
			return Err(NoTargetsUnder(start))
		}
	}
	Ok(named.keep_if(|item| prefixes.any(|start| under(item, start))))
}

## A file that a repository check reads. Skipping the check when the file has
## moved would look like a pass.
repository_file! = |root, name| {
	path = Path.join(root, name)
	if (Path.is_file!(path)?) Ok(path) else Err(RepositoryFixtureMissing(name))
}

## Copy the suite and point every application in it at one platform bundle.
## Targets keep their place under the suite root, so their relative imports of
## sibling modules and helper packages still resolve.
prepare_platform_tests! = |temporary, url, suite_root| {
	for directory in ["examples", "tests"] {
		copied = Path.join(temporary, directory)
		Path.copy_dir!(Path.join(suite_root, directory), copied)?
		for path in Files.roc_files!(copied)? {
			match RocSource.replace_platform_if_present(Path.read_utf8!(path)?, url)? {
				Updated(source) => Path.write_utf8!(path, source)?
				Unchanged => {}
			}
		}
	}
	Ok({})
}

Stage : [Check, Test, Build, Seed, Measure, Quality, Fuzz]

stages_for = |operation|
	match operation {
		Check => [Check]
		Test => [Test]
		Build => [Build]
		Seed => [Build, Seed, Measure, Quality]
		Fuzz => [Build, Fuzz]
		Bench | Proofs | Reports | Serve | Verdicts => []
		All => [Check, Test, Build, Seed, Measure, Quality, Fuzz]
	}

stage_name = |stage|
	match stage {
		Check => "check"
		Test => "test"
		Build => "build"
		Seed => "seed"
		Measure => "measure"
		Quality => "quality"
		Fuzz => "fuzz"
	}

## Run each stage over every case. A case that fails a stage is skipped by the
## stages after it; every other case carries on, so one run reports every
## failure. A switched off seed or fuzz run is a skip with its note.
run_operation! = |operation, settings, roc, cases, notes, work| {
	var $steps = []
	var $blocked = []
	for stage in stages_for(operation) {
		for item in cases {
			step = if $blocked.contains(item.name) {
				{ stage: stage_name(stage), name: item.name, outcome: Skip("an earlier step failed"), millis: 0 }
			} else {
				match skip_note(stage, item, notes) {
					Ok(note) => { stage: stage_name(stage), name: item.name, outcome: Skip(note), millis: 0 }
					Err(NotSkipped) => timed!(stage_name(stage), item.name, || run_step!(stage, settings, roc, item, work))
				}
			}
			if is_fail(step.outcome) {
				$blocked = $blocked.append(item.name)
			}
			$steps = $steps.append(step)
		}
	}
	$steps
}

is_fail = |outcome|
	match outcome {
		Fail(_) => Bool.True
		_ => Bool.False
	}

## Why `stage` is switched off for `item`, from its note in tests/targets.json.
skip_note = |stage, item, notes|
	match stage {
		Seed | Measure | Quality if item.skip_seed => Ok(SkipNotes.describe(notes, item.name, "seed"))
		Fuzz if item.skip_fuzz => Ok(SkipNotes.describe(notes, item.name, "fuzz"))
		_ => Err(NotSkipped)
	}

executable_path = |work, item| Path.join(Path.join(work, "executables"), item.name)

run_step! = |stage, settings, roc, item, work|
	match stage {
		Seed | Measure | Quality | Fuzz if !TargetSuites.members(settings.suites, item.name).is_empty() => suite_step!(stage, roc, item, work, settings.outcomes, TargetSuites.members(settings.suites, item.name).map(|member| (member.name, if (member.expected_failure) 1 else 0)))
		Check => run_quiet!(settings.verbose, roc, ["check", Path.to_os_str(item.path)], 0)
		Test => run_quiet!(settings.verbose, roc, ["test", Path.to_os_str(item.path)], 0)
		Build => {
			Path.create_all!(Path.join(work, "executables"))?
			run_quiet!(settings.verbose, roc, ["build", "--fuzz", Path.to_os_str(item.path), OsStr.from_str("--output=${Path.display(executable_path(work, item))}")], 0)?
			# A successful link must retain the compiler's executable ASLR.
			# Seed and fuzz stages also exercise startup after relocation.
			if Project.host_target!()? == X64Musl {
				bytes = Path.read_bytes!(executable_path(work, item))?
				Script.require!(bytes.take_first(6) == [127, 69, 76, 70, 2, 1] and bytes.drop_first(16).take_first(2) == [3, 0], "Linux target must be an ELF64 position-independent executable (ET_DYN)")?
			}
			Ok({})
		}
		Seed => {
			seed = seed_path!(item, work)?
			executable = Script.command(Path.to_os_str(executable_path(work, item)))
			run_quiet!(settings.verbose, executable, ["show", Path.to_os_str(seed)], 0)?
			run_quiet!(settings.verbose, executable, ["replay", Path.to_os_str(seed)], expected_code(item))
		}
		Measure => measure_step!(roc, item, work)
		Quality => quality_step!(roc, item, work, expected_for(settings.outcomes, item.name))
		Fuzz => fuzz_step!(settings, item, work)
	}

## A single binary keeps heterogeneous properties, examples, baselines and
## failures independent across both supervised and raw engine invocations.
suite_step! = |stage, roc, item, work, outcomes, members| {
	selected_members : List((Str, I32))
	selected_members = members
	# Each case has its own directory: two suites may name a member alike.
	# Keep the path short, since a suite on Windows fails when its paths are long.
	directory = Path.join(Path.join(Path.join(work, "suites"), item.name), stage_name(stage))
	Path.create_all!(directory)?
	executable = Script.command(Path.to_os_str(executable_path(work, item)))
	plain = Path.join(directory, "suite-plain")
	both_ways = stage == Measure and measured_both_ways.contains(item.name)
	if both_ways {
		run_quiet!(Bool.False, roc, ["build", Path.to_os_str(item.path), OsStr.from_str("--output=${Path.display(plain)}")], 0)?
	}
	for (name, failure_code) in selected_members {
		selector = OsStr.from_str("--target=${name}")
		stated = match expected_for(outcomes, "${item.name}/${name}") {
			Ok(entry) if stage == Quality => Ok(entry.check)
			Ok(entry) if stage == Fuzz => Ok(entry.fuzz)
			_ => Err(NoExpectedOutcome)
		}
		expected = match stated {
			Ok(report) => outcome_code(report.outcome)
			Err(_) => failure_code
		}
		args = match stage {
			Seed => [selector, "replay", Path.to_os_str(seed_path!(item, work)?)]
			Measure => [selector, "measure", Path.to_os_str(seed_path!(item, work)?)]
			Quality => [selector, "check", OsStr.from_str("--report-dir=${name}")]
			Fuzz => [selector, "explore", "--runs=100", OsStr.from_str("--report-dir=${name}")]
			_ => return Err(StepFailed("unexpected suite stage"))
		}
		output = executable.output!(args, directory)?
		if output.status != Exited(expected) {
			return Err(StepFailed("suite ${name} ${stage_name(stage)} failed\n${tail(output)}"))
		}
		if both_ways {
			from_plain = Script.command(Path.to_os_str(plain)).output!(args, directory)?
			if from_plain.status != output.status or from_plain.stdout_bytes != output.stdout_bytes {
				return Err(StepFailed("suite allocation observations differ when built without --fuzz\ninstrumented: ${tail(output)}\nordinary: ${tail(from_plain)}"))
			}
		}
		if stage == Quality or stage == Fuzz {
			report_path = Path.join(Path.join(directory, name), "report.json")
			report : { target : Str, outcome : Str, examples : List({ name : Str }) }
			report = Json.parse(Path.read_utf8!(report_path)?)?
			wanted = match stated {
				Ok(stated_report) => stated_report.outcome
				Err(_) => if (expected != 0) "finding" else if (stage == Quality and report.examples.is_empty()) "nothing_to_check" else "passed"
			}
			if report.target != name or report.outcome != wanted {
				return Err(StepFailed("suite selected the wrong property or report identity"))
			}
			match stated {
				Ok(stated_report) => require_report!(report_path, stated_report)?
				Err(_) => {}
			}
		}
	}
	if stage == Quality {
		listed = executable.output!(["--list-targets"], directory)?
		listed_properties = Str.split_on(Str.from_utf8_lossy(listed.stdout_bytes), "\n").map(Script.trim).keep_if(|line| !line.is_empty() and !line.contains("\t"))
		if listed.status != Exited(0) or listed_properties != selected_members.map(|member| member.0) {
			return Err(StepFailed("suite inventory changed"))
		}
		# `check` needs no name when the suite has one property to choose from.
		unnamed = executable.output!(["check"], directory)?
		unnamed_code = match selected_members {
			[only] => only.1
			_ => 2
		}
		if unnamed.status != Exited(unnamed_code) {
			return Err(StepFailed("check without a target chose the wrong properties\n${tail(unnamed)}"))
		}
		for args in [["--target=missing", "check"], ["--target=numbers", "--target=text", "check"]] {
			rejected = executable.output!(args, directory)?
			if rejected.status != Exited(2) {
				return Err(StepFailed("invalid suite selection was accepted"))
			}
		}
		for name in selected_members.keep_if(|member| member.1 == 0).map(|member| member.0) {
			selector = OsStr.from_str("--target=${name}")
			accepted = executable.output!([selector, "accept"], directory)?
			if accepted.status != Exited(0) or !Path.is_file!(Path.join(directory, "${name}_baseline.json"))? {
				return Err(StepFailed("suite did not keep independent baselines"))
			}
		}
		if item.name == "qualitySuite" {
			engine_workers!(executable, directory)?
		}
		if item.name == "starLoweringPolicy" {
			lowering_policy_checks!(executable, directory)?
		}
	}
	if stage == Fuzz {
		first = selected_members.first() ?? crash "suite fixture has no properties"
		output = executable.output!([OsStr.from_str("--target=${first.0}"), "raw", "-runs=10", "-jobs=2", "-workers=2"], directory)?
		if output.status != Exited(0) {
			return Err(StepFailed("raw engine workers lost target selection\n${tail(output)}"))
		}
	}
	Ok({})
}

## Build an ordinary fixture for the heterogeneous run and an instrumented
## fixture for the filtered campaign. Check both actual artifacts with SQLite.
suite_report_step! = |verbose, roc, fixture, findings_fixture, work| {
	directory = Path.join(work, "suite-report")
	Path.create_all!(directory)?
	plain = Path.join(directory, "plain")
	instrumented = Path.join(directory, "instrumented")
	plain_db = Path.join(directory, "plain.sqlite")
	instrumented_db = Path.join(directory, "instrumented.sqlite")
	verifier = Path.join(directory, "suite-artifact")
	zig = Script.command("zig")
	host = Project.host_target!()?
	run_quiet!(verbose, roc, ["build", "--debug", Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(plain)}")], 0)?
	run_quiet!(verbose, roc, ["build", "--debug", "--fuzz", Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(instrumented)}")], 0)?
	for (binary, database, options) in [(plain, plain_db, []), (instrumented, instrumented_db, ["--only=fuzz", "--target=counter-walk", "--time=1"])] {
		args = ["suite", "--timeout=30", OsStr.from_str("--db=${Path.display(database)}")].concat(options)
		output = Script.command(Path.to_os_str(binary)).output!(args, directory)?
		if output.status != Exited(0) {
			return Err(StepFailed("suite report fixture failed\n${tail(output)}"))
		}
	}
	# Every member of this suite ends with a finding, an error or a limit.
	findings = Path.join(directory, "findings")
	findings_db = Path.join(directory, "findings.sqlite")
	run_quiet!(verbose, roc, ["build", "--debug", Path.to_os_str(Path.join(findings_fixture, "main.roc")), OsStr.from_str("--output=${Path.display(findings)}")], 0)?
	findings_output = Script.command(Path.to_os_str(findings)).output!(["suite", "--timeout=30", OsStr.from_str("--source-dir=${Path.display(findings_fixture)}"), OsStr.from_str("--db=${Path.display(findings_db)}")], directory)?
	if findings_output.status != Exited(2) {
		return Err(StepFailed("suite of findings did not end with an error\n${tail(findings_output)}"))
	}
	run_quiet!(
		verbose,
		zig,
		[
			"build-exe",
			"-target",
			OsStr.from_str(host.spec().zig_target),
			"--dep",
			"report_db",
			"-cflags",
			"-O2",
			"--",
			"src/sqlite/report_sqlite.c",
			"-Mroot=tests/native/suite_artifact.zig",
			"-Mreport_db=src/report_db.zig",
			"-lc",
			OsStr.from_str("-femit-bin=${Path.display(verifier)}"),
		],
		0,
	)?
	run_quiet!(verbose, Script.command(Path.to_os_str(verifier)), [Path.to_os_str(plain_db), Path.to_os_str(instrumented_db), Path.to_os_str(findings_db)], 0)?
	Script.pass!("Suite reporting passed against both fixture builds and the suite of findings.")
}

## What a suite prints for proofs, in pairs: one that must pass beside one that
## must not. A line is matched up to the colon, so counts may change. The
## recording is read back, because it must say the same.
solve_verdicts_step! = |verbose, roc, fixture, work| {
	directory = Path.join(work, "solve-verdicts")
	Path.create_all!(directory)?
	binary = Path.join(directory, "verdicts")
	# These proofs are small, and an optimized build takes most of a minute.
	run_quiet!(verbose, roc, ["build", "--opt=dev", Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(binary)}")], 0)?
	suite! = |name, options, wanted, recorded| {
		database = Path.join(directory, name)
		args = ["suite", "--timeout=60", OsStr.from_str("--db=${Path.display(database)}")].concat(options)
		output = Script.command(Path.to_os_str(binary)).output!(args, directory)?
		printed = Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes))
		missing = wanted.keep_if(|line| !printed.contains(line))
		if output.status != Exited(1) or !missing.is_empty() {
			return Err(StepFailed("suite of proofs did not print ${Str.inspect(missing)}\n${tail(output)}"))
		}
		report = Script.command(Path.to_os_str(binary)).output!(["report", Path.to_os_str(database), "--format=json"], directory)?
		text = Str.from_utf8_lossy(report.stdout_bytes)
		unrecorded = recorded.keep_if(|part| !text.contains(part))
		if unrecorded.is_empty() {
			Ok({})
		} else {
			Err(StepFailed("the recording of proofs does not hold ${Str.inspect(unrecorded)}"))
		}
	}
	proofs = [
		"[verified] solve premise holds for some:",
		"[finding] solve premise never holds:",
		"[verified] solve premise holds, written with not:",
		"[finding] solve premise never holds, written with not:",
		"[inconclusive] solve side of an or is always true:",
		"was not broken, but its assumptions could not all be checked",
		"[verified] solve compared with itself:",
		"[verified] solve skips an addition that overflows:",
		"[verified] solve every factor of 12:",
	]
	# What a failed proof says about the compiled function.
	replayed = [
		"[finding] solve function-wrong-proof:",
		"The compiled function returns the same value on this input, 102, so it breaks the claim too",
		"[finding] solve function-crashes-proof:",
		"The compiled function crashes on this input too: Integer addition overflowed",
		"[finding] solve copy-wrong-proof:",
		"The symbolic copy in `copy-wrong-proof` disagrees with the compiled function",
		"[finding] solve copy-crashes-proof:",
		"The symbolic copy in `copy-crashes-proof` disagrees with the compiled function",
		"[verified] solve both-right-proof:",
	]
	notes = ["\"solve_values_tried\"", "\"solve_copy_differs\"", "\"solve_compiled_fails\"", "\"Vacuous\"", "\"Incomplete\"", "solve_claim_folds_to_true", "solve_skipped_crash", "solve_vacuity_unsupported"]
	suite!("plain.sqlite", ["--only=solve"], proofs.concat(replayed), notes)?
	suite!("certified.sqlite", ["--only=solve", "--certify"], proofs.concat(replayed), notes)?
	# A proof covers what the term evaluates. The compiled function also
	# crashes on what the term skips, so these must be found every time.
	suite!(
		"compiled.sqlite",
		["--only=fuzz"],
		[
			"[verified/caveat] fuzz function-wrong-check:",
			"[finding] fuzz function-crashes-check:",
			"[finding] fuzz copy-wrong-check:",
			"[finding] fuzz copy-crashes-check:",
			"[verified/caveat] fuzz both-right-check:",
			"[finding] fuzz gap-check:",
			"Integer subtraction overflowed",
			"[verified/caveat] fuzz gap-fixed-check:",
			"[finding] fuzz sum-bound-first-check:",
			"Integer addition overflowed",
			"[verified/caveat] fuzz sum-when-needed-check:",
		],
		["Integer subtraction overflowed", "Integer addition overflowed"],
	)?
	Script.pass!("A suite of proofs ended as each claim deserves.")
}

## One `suite --serve` process measures a workload twice. Each run completes,
## and the suite is readable at every moment in between.
measure_twice_step! = |binary, work| {
	directory = Path.join(work, "suite-serve")
	Path.create_all!(directory)?
	server = SuiteServer.start!(Path.to_os_str(binary), ["suite", "--only=bench", "--db=served.sqlite", "--serve", "--no-open"], directory)?
	result = measure_twice!(server)
	server.stop!()?
	result?
	Script.pass!("One suite server measured a workload twice.")
}

measure_twice! = |server| {
	_ = settled!(server)?
	for expected in [1, 2] {
		started = server.post!("/api/bench/runs", "{\"target_id\":1}")?
		if started.status != 202 {
			return Err(StepFailed("measurement ${U64.to_str(expected)} did not start: ${started.status.to_str()} ${started.body}"))
		}
		statuses = settled!(server)?
		if statuses.len() != expected or !statuses.all(|status| status == "verified") {
			return Err(StepFailed("measurement ${expected.to_str()} did not complete: ${Str.inspect(statuses)}"))
		}
	}
	Ok({})
}

## Wait until the server measures nothing, and return the status of every
## measurement so far. No request may fail meanwhile.
settled! = |server| {
	var $polls = 0.U64
	while $polls < 1200 {
		suite = server.get!("/api/suite")?
		listed = server.get!("/api/probes?target=1")?
		if suite.status != 200 or listed.status != 200 {
			return Err(StepFailed("a request during a measurement failed: ${suite.status.to_str()} ${suite.body}, ${listed.status.to_str()} ${listed.body}"))
		}
		state : { live : List({ busy : U64 }), probes : List({ status : Str }) }
		state = Json.parse(listed.body)?
		if !state.live.any(|live| live.busy == 1) {
			return Ok(state.probes.map(|probe| probe.status))
		}
		$polls = $polls + 1
		Sleep.millis!(50)?
	}
	Err(StepFailed("the server was still measuring after a minute"))
}

## A suite that ends before its checks do takes its server with it, and its
## report lists what was not checked. `binary` needs a suite of many seconds.
killed_suite_step! = |binary, work| {
	directory = Path.join(work, "suite-killed")
	Path.create_all!(directory)?
	_ = Script.command(Path.to_os_str(binary)).output!(["suite", "--db=whole.sqlite", "--only=solve"], directory)?
	# A second server says that the port is taken, and shows no other address.
	port_in_use! = |port| {
		output = Script.command(Path.to_os_str(binary)).output!(["serve", "whole.sqlite", "--no-open", OsStr.from_str("--port=${port.to_str()}")], directory)?
		printed = "${Str.from_utf8_lossy(output.stdout_bytes)}${Str.from_utf8_lossy(output.stderr_bytes)}"
		if output.status == Exited(2) and printed.contains("cannot listen on 127.0.0.1:${port.to_str()}") and !printed.contains("token=") {
			Ok({})
		} else {
			Err(StepFailed("`serve --port` with a port in use did not end with exit status 2\n${printed}"))
		}
	}
	ended_early! = |name, end!, verdict| {
		# With port 0 the printed address has the port that the system chose.
		server = SuiteServer.start!(Path.to_os_str(binary), ["suite", OsStr.from_str("--db=${name}.sqlite"), "--serve", "--no-open", "--port=0"], directory)?
		reached = server.get!("/api/suite")
		taken = port_in_use!(server.port)
		end!(server)?
		taken?
		if (reached.map_ok(|reply| reply.status) ?? 0) != 200 {
			return Err(StepFailed("the server is not at the address it printed: ${Str.inspect(reached)}"))
		}
		var $turns = 0.U64
		while server.get!("/api/suite").is_ok() {
			if $turns == 100 {
				return Err(StepFailed("the server of a suite that was ${name} still answers"))
			}
			$turns = $turns + 1
			Sleep.millis!(100)?
		}
		output = Script.command(Path.to_os_str(binary)).output!(["report", OsStr.from_str("${name}.sqlite")], directory)?
		report = Str.from_utf8_lossy(output.stdout_bytes)
		for expected in [verdict, "\n## Not run\n", " target(s) were not checked"] {
			if !report.contains(expected) {
				return Err(StepFailed("the report of a suite that was ${name} does not say `${expected}`\n${report}"))
			}
		}
		if report.contains("(exit 0)") {
			return Err(StepFailed("a suite that was ${name} passed\n${report}"))
		}
		Ok({})
	}
	ended_early!("killed", |server| server.kill!(), "\n- the suite ended without finishing: ")?
	# Nothing here can press Ctrl-C in a console of Windows.
	if Project.host_target!()? != Project.Target.X64Mingw {
		ended_early!("interrupted", |server| server.stop!(), "\nverdict: interrupted (exit 130): ")?
	}
	Script.pass!("A suite that ended early left no server and passed nothing it did not check.")
}

## Verify that a standalone Bench target exits 0 without arguments, and that a
## short sweep measures it. Shared runners are too noisy to judge its growth.
bench_step! = |verbose, roc, fixture, work| {
	directory = Path.join(work, "bench")
	Path.create_all!(directory)?
	binary = Path.join(directory, "workload")
	run_quiet!(verbose, roc, ["build", Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(binary)}")], 0)?
	cleared = Script.sealed_command!(Path.to_os_str(binary), [])?
	output = cleared.output!([], directory)?
	stdout = Str.from_utf8_lossy(output.stdout_bytes)
	if output.status != Exited(0) or !stdout.contains("NIL targets to check") or !stdout.contains("bench") {
		return Err(StepFailed("standalone bench target failed on no-arg invocation\n${tail(output)}"))
	}
	measured = cleared.output!(["bench", "--max-size=2000", "--time=0.2", "--min-time=0.1", "--cpu-time=0.2", "--fail-on=none"], directory)?
	if measured.status != Exited(0) or !Str.from_utf8_lossy(measured.stdout_bytes).contains("max_growth") {
		return Err(StepFailed("a short bench sweep failed\n${tail(measured)}"))
	}
	Script.pass!("A standalone workload ran without arguments and measured a short sweep.")
}

## Commands whose verdict or refusal must be exactly right: a run that was not
## judged is never a pass, and a failure keeps its own name. Each entry says
## how the command must exit and what it must and must not print.
verdict_step! = |verbose, roc, root, work| {
	directory = Path.join(work, "verdicts")
	Path.create_all!(directory)?
	binary = Path.join(directory, "suite")
	run_quiet!(verbose, roc, ["build", "--fuzz", Path.to_os_str(repository_file!(root, "tests/targets/fixtures/verdicts.roc")?), OsStr.from_str("--output=${Path.display(binary)}")], 0)?
	workload = Path.join(directory, "workload")
	run_quiet!(verbose, roc, ["build", Path.to_os_str(repository_file!(root, "examples/dedupeContacts/main.roc")?), OsStr.from_str("--output=${Path.display(workload)}")], 0)?
	Path.write_bytes!(Path.join(directory, "many"), List.repeat('A', 40))?
	Path.write_bytes!(Path.join(directory, "steps"), List.repeat(0, 40))?
	Path.write_bytes!(Path.join(directory, "large"), ['M'])?
	Path.write_bytes!(Path.join(directory, "endless"), ['L'])?
	Path.create_all!(Path.join(directory, "endless-corpus"))?
	Path.write_bytes!(Path.join(directory, "endless-corpus/endless"), ['L'])?
	Path.create_all!(Path.join(directory, "large-corpus"))?
	Path.write_bytes!(Path.join(directory, "large-corpus/large"), ['M'])?
	Path.write_utf8!(Path.join(directory, "words"), "\"good\"\nbad\n")?
	suite = Script.sealed_command!(Path.to_os_str(binary), ["TEMP", "TMP", "TMPDIR"])?
	bench = Script.sealed_command!(Path.to_os_str(workload), [])?
	var $others = []
	for path in ["tests/targets/fixtures/unrecorded.roc", "tests/targets/bench/jsonBench.roc"] {
		other = Path.join(directory, "other-${$others.len().to_str()}")
		run_quiet!(verbose, roc, ["build", Path.to_os_str(repository_file!(root, path)?), OsStr.from_str("--output=${Path.display(other)}")], 0)?
		$others = $others.append(Script.sealed_command!(Path.to_os_str(other), ["TEMP", "TMP", "TMPDIR"])?)
	}
	unrecorded = $others.get(0)?
	mixed = $others.get(1)?
	var $wrong = []
	for expected in verdict_table {
		command = match expected.program {
			Suite => suite
			Workload => bench
			Unrecorded => unrecorded
			Mixed => mixed
		}
		output = command.output!(expected.args.map(OsStr.from_str), directory)?
		printed = Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes))
		if output.status != Exited(expected.exit) or !expected.says.all(|text| printed.contains(text)) or expected.never.any(|text| printed.contains(text)) {
			$wrong = $wrong.append("`${Str.join_with(expected.args, " ")}` must exit with ${expected.exit.to_str()} and say ${Str.inspect(expected.says)}, and never ${Str.inspect(expected.never)}\n${tail(output)}")
		}
	}
	# Shrinking keeps the failure it was given, whatever values its message
	# shows, and ends by itself. The least length is known for each target.
	for (name, length) in [("two-bugs", 8), ("shows-input", 3), ("shows-number", 3), ("borrowed-words", 1), ("walk", 3), ("differential", 4)] {
		result = Path.read_bytes!(Path.join(directory, "${name}.min"))?
		if result.len() != length {
			$wrong = $wrong.append("the input that minimize kept for ${name} has ${result.len().to_str()} bytes, expected ${length.to_str()}")
		}
	}
	for name in ["walk", "differential"] {
		log = Path.read_utf8!(Path.join(directory, "${name}-report/run.log"))?
		if !log.contains("[roc-star failed check]") {
			$wrong = $wrong.append("the platform did not name the check of ${name} that failed")
		}
	}
	if !$wrong.is_empty() {
		return Err(StepFailed(Str.join_with($wrong, "\n\n")))
	}
	Script.pass!("Each command gave the verdict that its run earned.")
}

Verdict : { program : [Suite, Workload, Unrecorded, Mixed], args : List(Str), exit : I32, says : List(Str), never : List(Str) }

verdict_table : List(Verdict)
verdict_table = [
	{ program: Suite, args: ["chekc"], exit: 2, says: ["chekc"], never: [": passed"] },
	{ program: Workload, args: ["chekc"], exit: 2, says: ["chekc"], never: [": passed"] },
	{ program: Suite, args: ["--target=large", "run", "--runs=1", "--max-growth=alloc-bytes:1.5"], exit: 1, says: ["large: inconclusive"], never: [": passed"] },
	{ program: Suite, args: ["--target=two-bugs", "minimize", "many", "two-bugs.min"], exit: 0, says: ["this failure: BUG ONE", "the other: BUG TWO", "no smaller input in a complete pass"], never: [] },
	{ program: Suite, args: ["--target=shows-input", "minimize", "many", "shows-input.min"], exit: 0, says: ["(3 of 40 bytes)", "no smaller input in a complete pass"], never: ["another reason"] },
	{ program: Suite, args: ["--target=shows-number", "minimize", "many", "shows-number.min"], exit: 0, says: ["(3 of 40 bytes)", "no smaller input in a complete pass"], never: ["another reason"] },
	{ program: Suite, args: ["--target=borrowed-words", "minimize", "many", "borrowed-words.min"], exit: 0, says: ["(1 of 40 bytes)", "no smaller input: there is none to try"], never: ["another reason"] },
	{ program: Suite, args: ["--target=walk", "minimize", "steps", "walk.min", "--report-dir=walk-report"], exit: 0, says: ["(3 of 40 bytes)", "no smaller input in a complete pass"], never: ["another reason"] },
	{ program: Suite, args: ["--target=differential", "minimize", "many", "differential.min", "--report-dir=differential-report"], exit: 0, says: ["(4 of 40 bytes)", "no smaller input in a complete pass"], never: ["another reason"] },
	# A limit is no complete pass.
	{ program: Suite, args: ["--target=shows-input", "minimize", "many", "limited.min", "--runs=2", "--agent"], exit: 0, says: ["verdict: partly minimized (exit 0)", "stopped after 2 inputs (--runs)"], never: ["complete pass"] },
	# Without a recorded input nothing was checked, which is no pass.
	{ program: Unrecorded, args: ["--target=unrecorded", "check"], exit: 0, says: ["NIL targets to check", "unrecorded: it declares no example"], never: ["passed", "verified", "inconclusive"] },
	{ program: Unrecorded, args: ["--target=recording", "check"], exit: 0, says: ["NIL targets to check", "recording: it declares no recording"], never: ["passed", "verified", "inconclusive"] },
	{ program: Unrecorded, args: ["--target=sort", "check"], exit: 0, says: ["NIL targets to check", "sort: it is a bench workload"], never: ["passed", "verified", "inconclusive"] },
	{ program: Unrecorded, args: ["--target=unrecorded", "check", "--agent"], exit: 0, says: ["verdict: nothing_to_check (exit 0)"], never: ["passed", "verified", "trust: full"] },
	{ program: Unrecorded, args: ["--target=absent", "check"], exit: 2, says: ["unknown fuzz target name"], never: ["NIL"] },
	{ program: Unrecorded, args: ["--target=recorded", "check"], exit: 0, says: ["recorded: passed"], never: ["NIL"] },
	{ program: Mixed, args: ["check"], exit: 0, says: ["json-round-trip: passed", "NIL to check: encode and parse numbers, "], never: ["NIL targets"] },
	{ program: Unrecorded, args: ["suite", "--only=fuzz", "--db=mixed.sqlite"], exit: 0, says: ["] fuzz recorded: 1 example only", "[not run] fuzz unrecorded: it declares no example", "[not run] fuzz recording: it declares no recording"], never: ["NIL targets"] },
	{ program: Unrecorded, args: ["report", "mixed.sqlite", "--agent"], exit: 0, says: ["4 target(s) (1 verified, 0 bounded, 0 improved, 0 finding, 0 inconclusive, 0 error, 3 not run)"], never: ["trust: full"] },
	# A mutant that nothing tried has not survived.
	{ program: Unrecorded, args: ["suite", "--target=faults", "--db=faults.sqlite"], exit: 0, says: ["NIL targets to check", "[not run] fuzz_mutants faults: no example or saved input tried its mutants"], never: ["finding", "noticed", "killed"] },
	{ program: Unrecorded, args: ["suite", "--only=fuzz", "--target=unrecorded", "--db=nothing.sqlite"], exit: 0, says: ["NIL targets to check"], never: ["passed", "verified"] },
	# A profile without an input had nothing to do. One whose inputs were all
	# rejected, or whose campaign kept none, tried and shows nothing.
	{ program: Unrecorded, args: ["--target=unrecorded", "profile"], exit: 0, says: ["NIL targets to check", "unrecorded: it has no example or saved input to profile"], never: ["passed", "verified"] },
	{ program: Unrecorded, args: ["suite", "--only=profile", "--target=unrecorded", "--db=unprofiled.sqlite"], exit: 0, says: ["NIL targets to check", "[not run] profile unrecorded: it has no example or saved input to profile"], never: ["verified", "inconclusive"] },
	{ program: Suite, args: ["suite", "--only=profile", "--target=refuses", "--db=refuses.sqlite"], exit: 1, says: ["[inconclusive] profile refuses", "rejected every input"], never: ["NIL", "verified"] },
	# A mutant is killed by an input that passes without it, and by no other.
	{ program: Suite, args: ["suite", "--target=mutant-shares-bug", "--db=shares.sqlite"], exit: 1, says: ["[finding] fuzz_mutants mutant-shares-bug: 0/1 killed", "The original fails on an input that `the mutant` failed on"], never: ["verified"] },
	{ program: Suite, args: ["suite", "--target=mutant-rejected-input", "--db=rejected.sqlite"], exit: 1, says: ["[inconclusive] fuzz_mutants mutant-rejected-input: 0/1 killed", "The mutant `the mutant` is undecided: The original did not pass on this input"], never: ["verified", "[finding]"] },
	# An input that never ends is slow every time.
	{ program: Suite, args: ["--target=endless", "run", "endless-corpus", "--runs=0", "--timeout=1", "--report-dir=endless-run"], exit: 1, says: ["endless: failed", "used more processor time than the limit", "--timeout=1"], never: [": passed"] },
	{ program: Suite, args: ["--target=endless", "replay", "endless", "--timeout=1"], exit: 1, says: ["endless: failed", "used more processor time than the limit"], never: [": passed"] },
	{ program: Suite, args: ["--target=endless", "raw", "-timeout=1", "-runs=0", "endless-corpus"], exit: 77, says: ["[roc-star time limit] used", "Test unit written to"], never: ["libFuzzer: timeout"] },
	# A crash probe that never ends used its processor time.
	{ program: Suite, args: ["--target=probed", "replay", "endless", "--crash-probe-timeout-ms=300"], exit: 1, says: ["probed: failed", "ended as TimedOut"], never: [": passed"] },
	# A memory limit holds for one input too, so an input that broke it can be
	# replayed under it, and passes without it.
	{ program: Suite, args: ["--target=large", "run", "large-corpus", "--runs=0", "--memory-limit=60", "--report-dir=large-run"], exit: 1, says: ["large: failed", "used more memory than the limit", "--memory-limit=60"], never: [": passed"] },
	{ program: Suite, args: ["--target=large", "replay", "large", "--memory-limit=60", "--agent"], exit: 1, says: ["(oom)"], never: ["verdict: passed"] },
	{ program: Suite, args: ["--target=large", "replay", "large"], exit: 0, says: ["large: passed"], never: [] },
	# The input holds 64 MiB, so only the rest of the process passes this limit.
	{ program: Suite, args: ["--target=large", "run", "large-corpus", "--runs=0", "--memory-limit=64", "--report-dir=large-shared"], exit: 1, says: ["large: inconclusive", "no input is known to be at fault"], never: ["large: failed", ": passed"] },
	{ program: Suite, args: ["--target=large", "replay", "large", "--memory-limit=64"], exit: 1, says: ["large: inconclusive", "no input is known to be at fault"], never: ["large: failed", ": passed"] },
	{ program: Suite, args: ["--target=large", "raw", "-rss_limit_mb=60", "-runs=0", "large-corpus"], exit: 77, says: ["[roc-star memory limit] one input held 64 MiB", "Test unit written to"], never: ["libFuzzer: out-of-memory"] },
	{ program: Suite, args: ["--target=large", "replay", "large", "--memory-limit=1"], exit: 2, says: ["--memory-limit cannot be kept"], never: [": passed"] },
	{ program: Suite, args: ["--target=large", "show", "large", "--memory-limit=60"], exit: 2, says: ["--memory-limit applies only to"], never: [] },
	{ program: Suite, args: ["--target=large", "replay", "large", "--seed=1"], exit: 2, says: ["--seed applies only to run and explore"], never: [": passed"] },
	{ program: Suite, args: ["--target=large", "check", "--dictionary=words"], exit: 2, says: ["--dictionary applies only to run and explore"], never: [": passed"] },
	# libFuzzer would read these as other values, or not at all.
	{ program: Suite, args: ["--target=large", "run", "--runs=1", "--memory-limit=2g"], exit: 2, says: ["--memory-limit needs a whole number"], never: [": passed"] },
	{ program: Suite, args: ["--target=large", "run", "--runs=1", "--seed=4294967297"], exit: 2, says: ["--seed needs a whole number"], never: [": passed"] },
	{ program: Suite, args: ["--target=large", "run", "--runs=4294967297"], exit: 2, says: ["--runs needs a whole number"], never: [": passed"] },
	{ program: Suite, args: ["--target=large", "run", "--runs=1", "--dictionary=missing"], exit: 2, says: ["cannot read the dictionary missing"], never: [": passed"] },
	{ program: Suite, args: ["--target=large", "run", "--runs=1", "--dictionary=words"], exit: 2, says: ["line 2 of the dictionary words"], never: [": passed"] },
	{ program: Suite, args: ["suite", "--memory-limit=2g"], exit: 2, says: ["--memory-limit needs a whole number"], never: [] },
	{ program: Suite, args: ["--target=borrowed-words", "replay", "many", "--agent"], exit: 1, says: ["roc_crash"], never: ["performance_budget", "oom", "timeout"] },
]

## One seed of three crashes at every size. `bench`, its report for an agent,
## bench.json and the suite all fail and name the seed and its message.
bench_seed_crash_step! = |verbose, roc, fixture, work| {
	directory = Path.join(work, "bench-seed-crash")
	Path.create_all!(directory)?
	binary = Path.join(directory, "workload")
	run_quiet!(verbose, roc, ["build", Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(binary)}")], 0)?
	program = Script.command(Path.to_os_str(binary))
	short = ["--time=0.05", "--min-time=0.02", "--no-cpu"]
	for { arguments, wanted } in [
		{ arguments: ["bench"].concat(short), wanted: "1 of 3 instances failed: seed 2: in run: [roc crashed] seed two always crashes" },
		{ arguments: ["bench", "--agent"].concat(short), wanted: "verdict: FAIL (exit 1)" },
		{ arguments: ["suite", "--only=bench", "--db=crash.sqlite", "--agent"], wanted: "seed two always crashes" },
	] {
		output = program.output!(arguments, directory)?
		if output.status != Exited(1) or !Str.from_utf8_lossy(output.stdout_bytes).contains(wanted) {
			return Err(StepFailed("${Str.join_with(arguments.map(OsStr.display), " ")} did not fail for the crashed seed\n${tail(output)}"))
		}
	}
	report : { workloads : List({ cases : List({ failed : Str }) }) }
	report = Json.parse(Path.read_utf8!(Path.join(directory, ".roc-star/bench/bench.json"))?)?
	if !report.workloads.all(|workload| workload.cases.all(|c| c.failed.contains("seed 2"))) {
		return Err(StepFailed("bench.json does not name the crashed seed: ${Str.inspect(report)}"))
	}
	Script.pass!("A benchmark with one crashed seed failed everywhere it is reported.")
}

## A profile that cannot be kept or reported says which limit it met, and costs
## no measurement.
profile_limits_step! = |verbose, roc, fixture, work| {
	directory = Path.join(work, "profile-limits")
	Path.create_all!(directory)?
	binary = Path.join(directory, "limits")
	run_quiet!(verbose, roc, ["build", "--debug", Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(binary)}")], 0)?
	suite! = |name, message_limit, options, status, wanted| {
		database = Path.join(directory, name)
		args = ["suite", OsStr.from_str("--db=${Path.display(database)}")].concat(options)
		output = Cmd.new(Path.to_os_str(binary)).env("ROC_STAR_SUITE_MESSAGE_LIMIT", message_limit).args(args).cwd(directory).run!().map_err(|err| CommandRunFailed(err))?
		report = Script.command(Path.to_os_str(binary)).output!(["report", Path.to_os_str(database), "--format=json"], directory)?
		text = Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes).concat(report.stdout_bytes))
		missing = wanted.keep_if(|words| !text.contains(words))
		if output.status == Exited(status) and missing.is_empty() {
			Ok({})
		} else {
			Err(StepFailed("a suite did not say ${Str.inspect(missing)}\n${tail(output)}"))
		}
	}
	whole = "67108864"
	kept = "The times and counts there are complete."

	# A profile too long to report is left out. The case keeps what was
	# measured, and does not fail. BEN-15 in tests/behaviours.json does the
	# same for a recording that outgrows its memory.
	suite!("message.sqlite", "1000000", ["--target=many stacks"], 0, ["[verified/caveat] bench_workload many stacks", "At size 4, the allocation profile is missing: roc-star's own recording of the stacks takes ", "which may hold 976.6 KiB", kept])?

	# A profile's process holds every input, so no input is to blame.
	suite!("profile.sqlite", whole, ["--only=profile", "--memory-limit=1"], 1, ["[inconclusive] profile inputs: Not profiled: the inputs and roc-star's recording of them together held more than the limit of 1 MiB (--memory-limit)"])?

	# What cannot be made shorter says why it was not reported.
	suite!("refused.sqlite", "0", ["--only=profile", "--memory-limit=1"], 2, ["Did not run to the end: the verdict message to the suite holds 1 bytes, over the limit of 0"])?
	Script.pass!("A profile over a limit was left out, with its reason, and the measurements stayed.")
}

## A declared growth limit: linear code never fails its own, and quadratic code
## always does.
bench_growth_step! = |verbose, roc, fixture, work| {
	directory = Path.join(work, "bench-growth")
	Path.create_all!(directory)?
	build! = |name, arguments| {
		binary = Path.join(directory, name)
		run_quiet!(verbose, roc, ["build"].concat(arguments).concat([Path.to_os_str(fixture), OsStr.from_str("--output=${Path.display(binary)}")]), 0)?
		Ok(Script.command(Path.to_os_str(binary)))
	}
	report! = |{}| Path.read_utf8!(Path.join(directory, ".roc-star/bench/bench.json"))
	short = ["--time=0.2", "--min-time=0.1", "--cpu-time=0.2"]
	plain = build!("plain", ["--debug"])?

	linear = plain.output!(["bench", "linear", "--no-cpu"].concat(short), directory)?
	if linear.status != Exited(0) {
		return Err(StepFailed("linear code failed its linear limit\n${tail(linear)}"))
	}

	failing = plain.output!(["bench", "quadratic", "--no-cpu", "--fail-on=max-growth,super-linear"].concat(short), directory)?
	quadratic : GrowthReport
	quadratic = Json.parse(report!({})?)?
	if failing.status != Exited(1) or !Str.from_utf8_lossy(failing.stdout_bytes).contains("--fail-on=super-linear: quadratic: ") or !quadratic.workloads.all(|w| w.max_growth.judged and w.max_growth.over and !w.max_growth.note.is_empty()) {
		return Err(StepFailed("quadratic code did not fail its linear limit\n${tail(failing)}"))
	}
	# The error of a time is what its rounds differ by.
	if !quadratic.workloads.all(|w| w.cases.all(|c| c.rounds.len() > 1 and c.cpu_ns_error > 0 and c.rounds.fold(0, |sum, round| sum + round.runs) == c.runs)) {
		return Err(StepFailed("the timed runs of a case are not spread over rounds: ${Str.inspect(quadratic)}"))
	}

	# A case stopped by the clock is not judged, and nothing failed.
	for (arguments, says) in [(["--agent"], "verdict: INCONCLUSIVE (exit 1)"), ([], "NOT JUDGED and left out of the growth fits")] {
		late = plain.output!(["bench", "linear", "--no-cpu", "--timeout=0.001"].concat(arguments).concat(short), directory)?
		late_text = Str.from_utf8_lossy(late.stdout_bytes)
		if late.status != Exited(1) or !late_text.contains(says) or !late_text.contains("NOT JUDGED") or late_text.contains("FAIL") or late_text.contains("failed") {
			return Err(StepFailed("a case over its deadline was called a failure\n${tail(late)}"))
		}
	}

	# Neither four sizes nor a --fuzz build fails a time.
	if quadratic.workloads.any(|w| w.axes.any(|axis| axis.metric == "ns")) {
		four = plain.output!(["bench", "quadratic on four sizes", "--no-cpu"].concat(short), directory)?
		four_sizes : GrowthReport
		four_sizes = Json.parse(report!({})?)?
		four_text = Str.from_utf8_lossy(four.stdout_bytes)
		if four.status != Exited(0) or !four_text.contains("is not judged") or !four_sizes.workloads.all(|w| !w.max_growth.judged) {
			return Err(StepFailed("four sizes settled a limit on time\n${tail(four)}"))
		}
		# It still says which growth is ruled out, and never the growth it has.
		if !four_text.contains("0 kept, 0 exceeded, 1 NOT JUDGED") or four_text.contains("growth of n^1.") or four_text.contains("growth of n^2.0") {
			return Err(StepFailed("quadratic growth was ruled out of quadratic code\n${tail(four)}"))
		}
		fuzz = build!("fuzz", ["--fuzz"])?
		distorted = fuzz.output!(["bench", "quadratic", "--no-cpu"].concat(short), directory)?
		if distorted.status != Exited(0) or !Str.from_utf8_lossy(distorted.stdout_bytes).contains("a --fuzz build distorts time") {
			return Err(StepFailed("a --fuzz build judged a limit on time\n${tail(distorted)}"))
		}
	}

	# A limit that its sizes can never check fails before the clock matters, in
	# the same words everywhere, and never as a fault of the code. The other
	# workloads still run.
	never = "three sizes: max_growth Linear cannot be checked. It has 3 sizes (400, 800, 1600), and measuring how a cost grows takes at least 4, the largest at least 4 times the smallest. Try [100, 200, 400, 800, 1600]."
	for (arguments, says) in [([], "a fault in the benchmark, not in the code it measures; exit 1"), (["--agent"], "verdict: INCONCLUSIVE (exit 1): the max_growth of three sizes cannot be checked")] {
		few = plain.output!(["bench", "three sizes", "deep", "--no-cpu"].concat(arguments).concat(short), directory)?
		few_text = Str.from_utf8_lossy(few.stdout_bytes)
		early = Str.from_utf8_lossy(few.stderr_bytes)
		if few.status != Exited(1) or !few_text.contains(never) or !few_text.contains(says) or few_text.contains("FAIL") or few_text.contains("OVER") or !early.contains("bench: ${never}") or !few_text.contains("deep") {
			return Err(StepFailed("a limit that three sizes can never check did not say so\n${tail(few)}"))
		}
	}
	# So does one without cases, and a suite says the same. The second run
	# compares itself with the first.
	bare = "no cases: max_growth Linear cannot be checked. It has no cases."
	for arguments in [["bench", "no cases", "deep", "--no-cpu"], ["bench", "no cases", "deep", "--no-cpu", "--agent"]] {
		none = plain.output!(arguments.concat(short), directory)?
		none_text = Str.from_utf8_lossy(none.stdout_bytes)
		if none.status != Exited(1) or !none_text.contains(bare) or none_text.contains("FAIL") or !none_text.contains("deep") {
			return Err(StepFailed("a limit without cases did not say so\n${tail(none)}"))
		}
	}
	listed = plain.output!(["suite", "--target=no cases", "--db=none.sqlite"], directory)?
	if listed.status != Exited(1) or !Str.from_utf8_lossy(listed.stdout_bytes.concat(listed.stderr_bytes)).contains("max_growth Linear cannot be checked. It has no cases.") {
		return Err(StepFailed("a suite did not say that a limit without cases cannot be checked\n${tail(listed)}"))
	}
	# The command line removed or replaced these, so nothing is at fault.
	for arguments in [["three sizes", "--max-size=10"], ["no cases", "--max-size=10"]] {
		filtered = plain.output!(["bench", "--no-cpu"].concat(arguments).concat(short), directory)?
		filtered_text = Str.from_utf8_lossy(filtered.stdout_bytes)
		if filtered.status != Exited(0) or !filtered_text.contains("not measured: it has no cases") or filtered_text.contains("cannot be checked") {
			return Err(StepFailed("cases left out on the command line failed a limit\n${tail(filtered)}"))
		}
	}
	# Sizes from the command line are the user's choice, and so is the limit's.
	for (arguments, says) in [(["--sizes=400,800"], "is not judged: size: it has 2 sizes (400, 800)"), (["--fail-on=none"], "cannot be checked")] {
		allowed = plain.output!(["bench", "three sizes", "--no-cpu"].concat(arguments).concat(short), directory)?
		if allowed.status != Exited(0) or !Str.from_utf8_lossy(allowed.stdout_bytes).contains(says) {
			return Err(StepFailed("${Str.join_with(arguments.map(OsStr.display), " ")} did not keep a limit from failing\n${tail(allowed)}"))
		}
	}

	# A limit that cannot be judged says why.
	unusual = plain.output!(["bench", "instant", "sizes without a type", "fractions", "--no-cpu"].concat(short), directory)?
	sizes : { workloads : List({ name : Str, axes : List({ metric : Str }), cases : List({ label : Str }), max_growth : { judged : Bool, note : Str } }) }
	sizes = Json.parse(report!({})?)?
	says = |name, words| sizes.workloads.any(|w| w.name == name and !w.max_growth.judged and w.max_growth.note.contains(words))
	whole = sizes.workloads.any(|w| w.name == "sizes without a type" and w.cases.map(|c| c.label) == ["size 1024", "size 4096", "size 16384", "size 32768", "size 65536"] and !w.max_growth.note.contains("cannot"))
	unusual_text = Str.from_utf8_lossy(unusual.stdout_bytes)
	if unusual.status != Exited(1) or !whole or !says("fractions", "Sizes must be whole numbers") or !unusual_text.contains("fractions: max_growth Constant cannot be checked. ") {
		return Err(StepFailed("sizes were not read as the numbers they are: ${Str.inspect(sizes)}\n${tail(unusual)}"))
	}
	if sizes.workloads.any(|w| w.axes.any(|axis| axis.metric == "ns")) and !says("instant", " clock: give it larger sizes") {
		return Err(StepFailed("a run shorter than a clock tick gave another reason: ${Str.inspect(sizes)}"))
	}

	# Stacks deeper than a sample keeps are whole at both ends.
	# They grow as their input does, and fail no limit on growth.
	deep = plain.output!(["bench", "deep", "--fail-on=super-linear"].concat(short), directory)?
	deep_report : { workloads : List({ cases : List({ unwind : { max_depth : U64, rooted : U64, samples : U64 } }) }) }
	deep_report = Json.parse(report!({})?)?
	stacks = deep_report.workloads.fold([], |cases, w| cases.concat(w.cases)).map(|c| c.unwind)
	if deep.status != Exited(0) or !stacks.any(|unwind| unwind.max_depth > 3000) or !stacks.all(|unwind| unwind.rooted * 100 >= unwind.samples * 95) {
		return Err(StepFailed("deep stacks did not reach the entry point: ${Str.inspect(stacks)}\n${tail(deep)}"))
	}

	# The second run is of the same program: no change of time is claimed.
	_ = plain.output!(["bench", "linear", "--agent", "--no-cpu", "--output=again"].concat(short), directory)?
	again = plain.output!(["bench", "linear", "--agent", "--no-cpu", "--output=again"].concat(short), directory)?
	text = Str.from_utf8_lossy(again.stdout_bytes)
	if again.status != Exited(0) or !text.contains("(not judged)") or text.contains("x more)") or text.contains("x less)") {
		return Err(StepFailed("bench --agent claimed a change between two runs of one program\n${tail(again)}"))
	}
	Script.pass!("Growth limits, deep stacks and the change since the previous run claimed only what was measured.")
}

GrowthReport : {
	workloads : List(
		{
			axes : List({ metric : Str }),
			cases : List({ runs : U64, cpu_ns_error : F64, rounds : List({ runs : U64 }) }),
			max_growth : { judged : Bool, over : Bool, note : Str },
		},
	),
}

## Verify --policy, ROC_STAR_POLICY, suite worker inheritance, raw passthrough, and invalid policy errors.
lowering_policy_checks! = |executable, directory| {
	policy_dir = Path.join(directory, "policy-checks")
	Path.create_all!(policy_dir)?

	check_mode! = |idx, target_name, event_name, region_prefix, extra_args, env_mode| {
		rep_name = "check-${idx}"
		rep_dir = Path.join(policy_dir, rep_name)
		base_args = [OsStr.from_str("--target=${target_name}"), "check", OsStr.from_str("--report-dir=${rep_name}")].concat(extra_args)
		output = match env_mode {
			Ok(mode) => Cmd.new(executable.program).env("ROC_STAR_POLICY", OsStr.from_str(mode)).args(base_args).cwd(policy_dir).run!().map_err(|err| CommandRunFailed(err))?
			Err(NoValue) => executable.output!(base_args, policy_dir)?
		}
		if output.status != Exited(0) {
			return Err(StepFailed("lowering policy check ${rep_name} failed\n${tail(output)}"))
		}
		expected_mode = match env_mode {
			Ok(mode) => mode
			Err(NoValue) => match idx {
				"lss-dev" => "lss-dev"
				"boxy-speed-space" => "boxy-speed"
				"boxy-dev" => "boxy-dev"
				_ => "boxy-dev"
			}
		}
		report : { examples : List({ observations : List(Observation) }) }
		report = Json.parse(Path.read_utf8!(Path.join(rep_dir, "report.json"))?)?
		expected_region = "${region_prefix}:${expected_mode}"
		if !report.examples.any(|ex| ex.observations.any(|obs| obs.name == expected_region)) {
			return Err(StepFailed("expected observation region ${expected_region} missing in ${rep_name}"))
		}
		trace_text = Path.read_utf8!(Path.join(rep_dir, "example-0-original-trace.json"))?
		if !trace_text.contains("\"name\":\"${event_name}\"") or !trace_text.contains("\"value\":\"${expected_mode}\"") {
			return Err(StepFailed("expected trace event ${event_name}=${expected_mode} missing in ${rep_name}"))
		}
		Ok({})
	}

	check_mode!("lss-dev", "policy-property", "lowering_policy", "policy", ["--policy=lss-dev"], Err(NoValue))?
	check_mode!("boxy-speed-space", "policy-property", "lowering_policy", "policy", ["--policy", "boxy-speed"], Err(NoValue))?
	check_mode!("boxy-speed-env", "policy-property", "lowering_policy", "policy", [], Ok("boxy-speed"))?
	check_mode!("boxy-dev", "policy-property", "lowering_policy", "policy", ["--policy=boxy-dev"], Err(NoValue))?
	check_mode!("worker-boxy-dev", "policy-worker", "worker_policy", "worker-policy", ["--policy=boxy-dev"], Err(NoValue))?

	raw_out = executable.output!(["--target=policy-property", "raw", "--policy=bogus", "-runs=0"], policy_dir)?
	if raw_out.status != Exited(0) {
		return Err(StepFailed("raw mode rejected --policy passthrough\n${tail(raw_out)}"))
	}

	for bad_args in [
		["--target=policy-property", "--policy=invalid-mode", "check"],
		["--target=policy-property", "--policy=", "check"],
		["--target=policy-property", "--policy=lss-dev", "--policy=boxy-dev", "check"],
	] {
		rejected = executable.output!(bad_args, policy_dir)?
		if rejected.status != Exited(2) {
			return Err(StepFailed("invalid policy CLI flags were accepted: ${Str.join_with(bad_args.map(OsStr.display), " ")}"))
		}
	}

	bad_env = Cmd.new(executable.program).env("ROC_STAR_POLICY", "invalid-mode").args(["--target=policy-property", "check"]).cwd(policy_dir).run!().map_err(|err| CommandRunFailed(err))?
	if bad_env.status != Exited(2) {
		return Err(StepFailed("invalid ROC_STAR_POLICY was accepted"))
	}

	# The suite hands the option to its workers, and `check` tried each mode.
	recorded = executable.output!(["suite", "--policy=boxy-dev", "--db=policy.sqlite", "--time=1"], policy_dir)?
	if recorded.status != Exited(0) {
		return Err(StepFailed("suite --policy=boxy-dev failed\n${tail(recorded)}"))
	}
	db = Sqlite.open!(Path.join(policy_dir, "policy.sqlite"), { mode: ReadOnly })?
	seen = db.query_all!(Sqlite.Query.new("SELECT DISTINCT name || '=' || payload FROM trace WHERE name IN ('lowering_policy', 'worker_policy') ORDER BY 1", []), Sqlite.Decoder.value(0))?
	db.close!()?
	if seen != [String("lowering_policy=\"boxy-dev\""), String("worker_policy=\"boxy-dev\"")] {
		return Err(StepFailed("the workers of a suite did not get its policy: ${Str.inspect(seen)}"))
	}
	Ok({})
}

## A case that is expected to fail must fail the way a target failure does.
expected_code = |item| if (item.expected_failure) 1 else 0

## Run one command of a step and require `expected` as its exit code. The
## output is kept and shown only on failure, so a passing run prints one line
## per step; `--verbose` shows everything as it happens.
run_quiet! : Bool, Script.Command, List(OsStr), I32 => Try({}, _)
run_quiet! = |verbose, command, args, expected| {
	display = Str.join_with([command.program].concat(args).map(OsStr.display), " ")
	if verbose {
		Stdout.line!("$ ${display}")?
		code = Script.exit_code!(command.cmd(args))?
		if (code == expected) Ok({}) else Err(StepFailed("`${display}` exited with code ${code.to_str()}, expected ${expected.to_str()}"))
	} else {
		output = command.output!(args, Path.utf8("."))?
		match output.status {
			Exited(code) if code == expected => Ok({})
			Exited(code) => Err(StepFailed("`${display}` exited with code ${code.to_str()}, expected ${expected.to_str()}\n${tail(output)}"))
			Signaled(signal) => Err(StepFailed("`${display}` ended on signal ${Str.inspect(signal)}\n${tail(output)}"))
		}
	}
}

## The last lines of a command's output, enough to act on a failure.
tail = |output| {
	lines = Str.from_utf8_lossy(output.stdout_bytes.concat(output.stderr_bytes)).split_on("\n").keep_if(|line| !line.is_empty())
	Str.join_with(lines.drop_first(if (lines.len() > 30) lines.len() - 30 else 0), "\n")
}

## Cases with an example, goals, named regions and several members, built with
## and without `--fuzz` to compare what each build measures.
measured_both_ways : List(Str)
measured_both_ways = ["qualityInputs", "qualityGoals", "starCounters", "qualitySuite"]

## Measure the actual property, requiring a completed observation inventory.
## Instrumented and ordinary builds must observe the same allocator statistics,
## which needs a second build.
measure_step! = |roc, item, work| {
	seed = seed_path!(item, work)?
	directory = Path.join(Path.join(work, "measure"), item.name)
	Path.create_all!(directory)?
	executable = Script.command(Path.to_os_str(executable_path(work, item)))
	measure_args = if (item.name == "qualityLateRule")
		["measure", Path.to_os_str(seed), "--report-dir=late-rule-recording"]
	else
		["measure", Path.to_os_str(seed)]
	measured = executable.output!(measure_args, directory)?
	match (item.expected_failure, measured.status) {
		(True, Exited(1)) => {
			if item.name == "qualityLateRule" {
				trace : { metric_valid : Bool, trace_rules_valid : Bool, trace_rules_passed : Bool, complete : Bool }
				trace = Json.parse(Path.read_utf8!(Path.join(directory, "late-rule-recording/example-0-original-trace.json"))?)?
				if !trace.metric_valid or trace.trace_rules_valid or trace.trace_rules_passed or trace.complete {
					return Err(StepFailed("a late trace rule changed allocation validity or lost its unfinished original observation"))
				}
			}
			Ok({})
		}
		(True, _) => Err(StepFailed("measure did not report the expected finding"))
		(False, Exited(0)) => {
			observations : List(Observation)
			observations = Json.parse(Str.from_utf8_lossy(measured.stdout_bytes))?
			if observations.is_empty() or !observations.all(|region| region.complete) or !observations.any(|region| region.name == "$property") {
				return Err(StepFailed("measure returned an incomplete property inventory"))
			}
			if !measured_both_ways.contains(item.name) {
				return Ok({})
			}
			plain = Path.join(Path.join(work, "plain"), item.name)
			Path.create_all!(Path.join(work, "plain"))?
			run_quiet!(Bool.False, roc, ["build", Path.to_os_str(item.path), OsStr.from_str("--output=${Path.display(plain)}")], 0)?
			from_plain = Script.command(Path.to_os_str(plain)).output!(["measure", Path.to_os_str(seed)], directory)?
			if from_plain.status != Exited(0) or from_plain.stdout_bytes != measured.stdout_bytes {
				return Err(StepFailed("allocation observations differ when built without --fuzz"))
			}
			Ok({})
		}
		(False, _) => Err(StepFailed("measure failed\n${tail(measured)}"))
	}
}

## The real executable checks and accepts its source-authored inventory.
quality_step! = |roc, item, work, stated| {
	# Without an entry, the declared examples must pass.
	wanted = match stated {
		Ok(entry) => entry.check
		Err(_) => { outcome: "passed", goals: "" }
	}
	directory = Path.join(Path.join(work, "quality"), item.name)
	Path.create_all!(directory)?
	executable = Script.command(Path.to_os_str(executable_path(work, item)))
	listed = executable.output!(["examples"], directory)?
	if listed.status != Exited(0) {
		return Err(StepFailed("examples failed\n${tail(listed)}"))
	}
	checked = executable.output!(["check", "--report-dir=unbaselined"], directory)?
	if checked.status != Exited(outcome_code(wanted.outcome)) {
		return Err(StepFailed("declared examples did not end ${wanted.outcome}\n${tail(checked)}"))
	}
	# A target without an example has nothing to check, and only such a target.
	if listed.stdout_bytes.is_empty() != Str.from_utf8_lossy(checked.stdout_bytes).contains("NIL targets to check") {
		return Err(StepFailed("the check does not say whether it checked an example\n${tail(checked)}"))
	}
	if !wanted.goals.is_empty() {
		require_report!(Path.join(directory, "unbaselined/report.json"), wanted)?
	}
	if item.name == "qualityLifetimes" {
		report : { examples : List({ observations : List(Observation) }) }
		report = Json.parse(Path.read_utf8!(Path.join(directory, "unbaselined/report.json"))?)?
		expected : AllocationStats
		expected = { allocs: 0, reallocs: 0, deallocs: 0, requested_bytes: 0, entry_live_allocs: 0, entry_live_bytes: 0, exit_live_allocs: 0, exit_live_bytes: 0, peak_live_bytes: 0 }
		if report.examples.len() != 2 or !report.examples.all(|example| example.observations.len() == 1 and example.observations.all(|region| region.name == "$property" and region.stats == expected)) {
			return Err(StepFailed("scalar property measurements included fixture or decoder ownership cleanup"))
		}
	}
	if item.name == "qualityReturnedValues" {
		report : { examples : List({ observations : List(Observation) }) }
		report = Json.parse(Path.read_utf8!(Path.join(directory, "unbaselined/report.json"))?)?
		if report.examples.len() != 2 or !report.examples.all(
			|example| {
				unused = example.observations.keep_if(|region| region.name == "unused observation")
				unused.len() == 1 and unused.all(
					|region| {
						stats = region.stats
						stats.allocs == 1 and stats.reallocs == 0 and stats.deallocs == 0
							and stats.exit_live_allocs == stats.entry_live_allocs + 1
							and stats.exit_live_bytes == stats.entry_live_bytes + stats.requested_bytes
							and stats.peak_live_bytes == stats.exit_live_bytes
					},
				)
			},
		) {
			return Err(StepFailed("an unused measured return was dropped before its observation boundary"))
		}
	}
	if item.name == "qualityGoals" {
		report : { outcome : Str, goals : { status : Str, declared : U64, reached : U64, inventory : List({ name : Str, reached : Bool, inputs : U64 }) } }
		report = Json.parse(Path.read_utf8!(Path.join(directory, "unbaselined/report.json"))?)?
		if report.outcome != "passed" or report.goals.status != "reached" or report.goals.declared != 3 or report.goals.reached != 3 or !report.goals.inventory.any(|goal| goal.name == "checked" and goal.inputs == 2) {
			return Err(StepFailed("the declared examples did not reach every declared goal"))
		}
		goal_witnesses!(executable, directory, report.goals.inventory.map(|goal| goal.name))?
	}
	if item.name == "qualityLifetimes" {
		# A target that declares no goal adds nothing to coverage.
		explored = executable.output!(["explore", "goal-free-corpus", "--runs=1", "--report-dir=goal-free"], directory)?
		log = Path.read_utf8!(Path.join(directory, "goal-free/run.log"))?
		if explored.status != Exited(0) or !log.contains("Loaded 1 modules") {
			return Err(StepFailed("a target without goals registered more than its own coverage\n${tail(explored)}"))
		}
	}
	if item.name == "coverageGuided" {
		coverage_feedback!(roc, item, work, directory)?
		guide_commands!(executable, directory)?
		engine_merge!(executable, directory)?
	}
	if item.name == "engineBoundary" {
		engine_boundary!(executable, directory)?
	}
	if item.name == "failureArtifact" {
		# Without arguments a program searches until it finds a failure, so the
		# one that fails at once shows it without waiting for a campaign.
		no_arg = Script.sealed_command!(Path.to_os_str(executable_path(work, item)), [])?.output!([], directory)?
		if no_arg.status != Exited(1) or !Str.from_utf8_lossy(no_arg.stdout_bytes).contains("crashing-target: failed") {
			return Err(StepFailed("a target without arguments did not report its failure under cleared env\n${tail(no_arg)}"))
		}
	}
	if item.name == "starCounters" {
		cleared = Script.sealed_command!(Path.to_os_str(executable_path(work, item)), [])?
		for help_args in [["--help"], ["run", "--help"]] {
			helped = cleared.output!(help_args, directory)?
			if helped.status != Exited(0) or !Str.from_utf8_lossy(helped.stdout_bytes).contains("roc-star:") {
				return Err(StepFailed("help invocation failed under cleared env\n${tail(helped)}"))
			}
		}
		raw_out = executable.output!(["raw", "--policy=bogus", "-runs=0"], directory)?
		if raw_out.status != Exited(0) {
			return Err(StepFailed("single-target raw mode rejected --policy passthrough\n${tail(raw_out)}"))
		}
	}
	if item.name == "fuzzDecodeValidation" {
		decode_validation_checks!(executable, directory)?
	}
	if !Script.trim(Str.from_utf8_lossy(listed.stdout_bytes)).is_empty() {
		accepted = executable.output!(["accept", "--report-dir=accept"], directory)?
		if accepted.status != Exited(0) {
			return Err(StepFailed("accept failed\n${tail(accepted)}"))
		}
		matched = executable.output!(["check", "--report-dir=matched"], directory)?
		if matched.status != Exited(outcome_code(wanted.outcome)) {
			return Err(StepFailed("accepted observations did not match\n${tail(matched)}"))
		}
		report : { baseline_status : Str }
		report = Json.parse(Path.read_utf8!(Path.join(directory, "matched/report.json"))?)?
		if report.baseline_status != "matched" {
			return Err(StepFailed("baseline was not matched"))
		}
		ratchet!(executable, directory, wanted.outcome)?
	}
	Ok({})
}

## libFuzzer starts its own workers. Each keeps the selected target, writes its
## own log, and is reported when it fails. This holds in any folder, and on
## Windows for a program built without an `.exe` suffix.
engine_workers! = |built, directory| {
	names = if (Project.host_target!()? == X64Mingw) ["suite", "suite.exe"] else ["suite"]
	for name in names {
		folder = Path.join(Path.join(directory, "${name}-workers"), "workers' folder (é) & co")
		Path.create_all!(folder)?
		program = Path.join(folder, name)
		Path.copy!(Path.from_os_str(built.program), program)?
		executable = Script.command(Path.to_os_str(program))
		for (target, passes, says) in [("numbers", Bool.True, "Done 10 runs"), ("failures", Bool.False, "selected failure property")] {
			output = executable.output!([OsStr.from_str("--target=${target}"), "raw", "-runs=10", "-jobs=2", "-workers=2"], folder)?
			if (output.status == Exited(0)) != passes {
				return Err(StepFailed("the engine misreported the workers of ${target} in ${Path.display(program)}\n${tail(output)}"))
			}
			for log in ["fuzz-0.log", "fuzz-1.log"] {
				if !Str.from_utf8_lossy(Path.read_bytes!(Path.join(folder, log))?).contains(says) {
					return Err(StepFailed("${log} of ${target} does not say `${says}`\n${tail(output)}"))
				}
			}
		}
	}
	Ok({})
}

## The ways an input can end at the host's boundary with the engine, one input
## each: every command tells the same story about it, and none loses the input.
engine_boundary! = |executable, directory| {
	expect! = |args, code, says| {
		output = executable.output!(args, directory)?
		stated = "${Str.from_utf8_lossy(output.stdout_bytes)}${Str.from_utf8_lossy(output.stderr_bytes)}"
		if output.status == Exited(code) and stated.contains(says) {
			Ok({})
		} else {
			Err(StepFailed("`${Str.join_with(args.map(OsStr.display), " ")}` did not end with ${code.to_str()} and say `${says}`\n${stated}"))
		}
	}
	for name in ["r", "f", "l", "d", "h"] {
		Path.create_all!(Path.join(directory, "inputs/${name}"))?
		Path.write_utf8!(Path.join(directory, "inputs/${name}/input"), name)?
	}
	# A rejected input breaks no trace rule, not even `forbidden!`. The same
	# events in a kept input do.
	expect!(["explore", "inputs/r", "--runs=1", "--report-dir=explored-r"], 0, "engine-boundary: passed")?
	expect!(["replay", "inputs/r/input"], 1, "The target rejected the input")?
	expect!(["explore", "inputs/f", "--runs=1", "--report-dir=explored-f"], 1, "trace rule failed")?
	expect!(["replay", "inputs/f/input"], 1, "`wrote` must not happen")?
	# The time before a crash probe is not the probe's: a re-executed child has
	# to repeat it.
	expect!(["replay", "inputs/l/input", "--crash-probes=reexec", "--crash-probe-timeout-ms=500", "--timeout=60"], 0, "engine-boundary: passed")?
	# A stack overflow leaves the input behind, and is a native crash.
	expect!(["explore", "inputs/d", "--runs=1", "--report-dir=explored-d"], 1, "deadly signal")?
	if !Path.read_utf8!(Path.join(directory, "explored-d/report.json"))?.contains("\"finding_kind\":\"native_crash\"") {
		return Err(StepFailed("`explore` did not report a stack overflow as a native crash"))
	}
	expect!(["replay", "inputs/d/input"], 1, "stopped by a native crash")?
	overflowed = executable.output!(["raw", "inputs/d", "-runs=1", "-artifact_prefix=raw-"], directory)?
	saved = Path.list!(directory)?.keep_if(|path| Path.display(path).contains("raw-crash-"))
	if overflowed.status == Exited(0) or saved.len() != 1 {
		return Err(StepFailed("`raw` lost the input that overflowed the stack\n${tail(overflowed)}"))
	}
	# A size that no machine has is a mistake in the program.
	expect!(["explore", "inputs/h", "--runs=1", "--report-dir=explored-h"], 1, "bytes in one allocation")?
	expect!(["replay", "inputs/h/input"], 1, "bytes in one allocation")
}

## Encode RFZ v1 BoundedItem payloads and verify live host decode rejection semantics.
decode_validation_checks! = |executable, directory| {
	encode_u64_le : U64 -> List(U8)
	encode_u64_le = |value| {
		var $out = []
		var $rem = value
		var $i = 0
		while $i < 8 {
			$out = $out.append(U64.to_u8_wrap($rem))
			$rem = $rem // 256
			$i = $i + 1
		}
		$out
	}

	encode_str_field : Str -> List(U8)
	encode_str_field = |text| {
		bytes = text.to_utf8()
		[0].concat(encode_u64_le(bytes.len())).concat(bytes)
	}

	encode_list_u8 : List(U8) -> List(U8)
	encode_list_u8 = |items| {
		var $out = [20].concat(encode_u64_le(items.len()))
		for x in items {
			$out = $out.append(2).append(x)
		}
		$out
	}

	encode_record : List((Str, List(U8))) -> List(U8)
	encode_record = |fields| {
		var $out = [82, 70, 90, 1, 1, 21].concat(encode_u64_le(fields.len()))
		for (k, v) in fields {
			kb = k.to_utf8()
			$out = $out.concat(encode_u64_le(kb.len())).concat(kb).concat(v)
		}
		$out
	}

	cases = [
		(
			"bad-valid",
			"decode_malformed",
			encode_record([
				("values", encode_list_u8([1])),
				("label", encode_str_field("ok")),
				("minimum", [2, 90]),
				("maximum", [2, 10]),
			]),
		),
		(
			"bad-list",
			"decode_budget",
			encode_record([
				("values", encode_list_u8(List.repeat(1.U8, 9))),
				("label", encode_str_field("ok")),
				("minimum", [2, 10]),
				("maximum", [2, 20]),
			]),
		),
		(
			"bad-str",
			"decode_budget",
			encode_record([
				("values", encode_list_u8([1])),
				("label", encode_str_field(Str.repeat("x", 33))),
				("minimum", [2, 10]),
				("maximum", [2, 20]),
			]),
		),
		(
			"bad-unknown-str",
			"decode_budget",
			encode_record([
				("values", encode_list_u8([1])),
				("label", encode_str_field("ok")),
				("minimum", [2, 10]),
				("maximum", [2, 20]),
				("unknown_extra", encode_str_field(Str.repeat("z", 33))),
			]),
		),
	]

	rejected_text = "<rejected: malformed input or decoding budget exceeded>"
	for (name, expected_reason, payload) in cases {
		bin_path = Path.join(directory, "${name}.bin")
		Path.write_bytes!(bin_path, payload)?
		shown = executable.output!(["show", Path.to_os_str(bin_path)], directory)?
		if shown.status != Exited(0) or Script.trim(Str.from_utf8_lossy(shown.stdout_bytes)) != rejected_text {
			return Err(StepFailed("show did not render rejection for ${name}\n${tail(shown)}"))
		}
		rep_dir = "replay-${name}"
		replayed = executable.output!(["replay", Path.to_os_str(bin_path), OsStr.from_str("--report-dir=${rep_dir}")], directory)?
		if replayed.status != Exited(1) or !Str.from_utf8_lossy(replayed.stderr_bytes).contains("(${expected_reason})") {
			return Err(StepFailed("replay did not report ${expected_reason} for ${name}\n${tail(replayed)}"))
		}
		report : { outcome : Str, examples : List({ outcome : Str, observations : List(Observation) }) }
		report = Json.parse(Path.read_utf8!(Path.join(Path.join(directory, rep_dir), "report.json"))?)?
		if report.outcome != "finding" or report.examples.len() != 1 or report.examples.any(|ex| ex.outcome != "rejected" or !ex.observations.is_empty()) {
			return Err(StepFailed("rejected input ${name} entered test! or produced unexpected report"))
		}
	}
	Ok({})
}

## Accepted observations are ceilings. Raising every accepted peak (a leading
## 9 makes any number larger) turns the same observations into improvements:
## they pass, and `accept` tightens the file back to what it was.
ratchet! = |executable, directory, outcome| {
	first = executable.output!(["accept", "--baseline=ratchet.json", "--report-dir=ratchet-accept"], directory)?
	if first.status != Exited(0) {
		return Err(StepFailed("accept failed\n${tail(first)}"))
	}
	baseline = Path.join(directory, "ratchet.json")
	accepted = Path.read_utf8!(baseline)?
	key = "\"peak_live_bytes\":"
	Path.write_utf8!(baseline, Str.join_with(accepted.split_on(key), "${key}9"))?
	improved = executable.output!(["check", "--baseline=ratchet.json", "--report-dir=improved"], directory)?
	if improved.status != Exited(outcome_code(outcome)) {
		return Err(StepFailed("observations below their ceilings did not pass\n${tail(improved)}"))
	}
	report : { baseline_status : Str, baseline_comparison : { improved : List({ statistic : Str }), next_command : Str } }
	report = Json.parse(Path.read_utf8!(Path.join(directory, "improved/report.json"))?)?
	# PowerShell needs quotes around an argument with a dot in it.
	accepts_ratchet = ["accept --baseline=ratchet.json", "accept '--baseline=ratchet.json'"].any(|command| report.baseline_comparison.next_command.contains(command))
	if report.baseline_status != "improved" or report.baseline_comparison.improved.is_empty() or !report.baseline_comparison.improved.all(|change| change.statistic == "peak_live_bytes") or !accepts_ratchet {
		return Err(StepFailed("observations below their ceilings were not reported as improvements"))
	}
	tightened = executable.output!(["accept", "--baseline=ratchet.json", "--report-dir=tightened"], directory)?
	if tightened.status != Exited(0) or Path.read_utf8!(baseline)? != accepted {
		return Err(StepFailed("accept did not tighten the ceilings to the observations\n${tail(tightened)}"))
	}
	Ok({})
}

## The commands of the getting-started guide, from finding a bug to retaining
## it, in a folder whose name has spaces and a letter outside ASCII, with the
## executable named as the guide names it: without `.exe` on Windows.
guide_commands! = |built, directory| {
	folder = Path.join(directory, "a folder for café & co")
	Path.create_all!(folder)?
	program = Path.join(folder, "guided-target")
	Path.copy!(Path.from_os_str(built.program), program)?
	executable = Script.command(Path.to_os_str(program))
	steps : List((List(OsStr), I32))
	steps = [
		(["run", "--seed=1", "--runs=4000000", "--report-dir=first run"], 1),
		(["show", "first run/original-input.bin"], 0),
		(["replay", "first run/original-input.bin"], 1),
		(["minimize", "first run/original-input.bin", "smallest crash", "--time=5"], 0),
		(["show", "smallest crash"], 0),
		(["replay", "smallest crash"], 1),
		(["retain", "smallest crash", "--name", "previous-crash", "--output=kept inputs"], 0),
		(["explore", "a corpus", "--seed=2", "--runs=2000", "--report-dir=second run"], 0),
		(["reduce-corpus", "a corpus", "reduced corpus"], 0),
	]
	for (args, code) in steps {
		output = executable.output!(args, folder)?
		if output.status != Exited(code) {
			return Err(StepFailed("`${Str.join_with(args.map(OsStr.display), " ")}` did not exit with ${code.to_str()} in a folder with spaces\n${tail(output)}"))
		}
	}
	if Path.read_bytes!(Path.join(folder, "smallest crash"))? != Str.to_utf8("ROC!") {
		return Err(StepFailed("minimize did not reduce the planted bug to its four bytes"))
	}
	if Path.list!(Path.join(folder, "reduced corpus"))?.is_empty() {
		return Err(StepFailed("reduce-corpus kept nothing"))
	}
	Ok({})
}

## libFuzzer's own merge, with the corpora before its flags: the worker does not
## take a folder for a command, the input that reaches more is kept, and the one
## that reaches nothing new is not. A merge whose worker cannot read an input
## fails.
engine_merge! = |built, directory| {
	folder = Path.join(directory, "a merge (é) & co")
	program = Path.join(folder, "merge-target")
	kept = Path.join(folder, "kept inputs")
	found = Path.join(folder, "found inputs")
	Path.create_all!(kept)?
	Path.create_all!(found)?
	Path.copy!(Path.from_os_str(built.program), program)?
	Path.write_bytes!(Path.join(kept, "old"), "xx".to_utf8())?
	Path.write_bytes!(Path.join(found, "same"), "yy".to_utf8())?
	Path.write_bytes!(Path.join(found, "new"), "ROCx".to_utf8())?
	executable = Script.command(Path.to_os_str(program))
	merged = executable.output!(["raw", "kept inputs", "found inputs", "-merge=1"], folder)?
	var $contents = []
	for path in Path.list!(kept)? {
		$contents = $contents.append(Path.read_bytes!(path)?)
	}
	if merged.status != Exited(0) or $contents.len() != 2 or !$contents.contains("ROCx".to_utf8()) {
		return Err(StepFailed("merge did not keep exactly the input that reaches more\n${tail(merged)}"))
	}
	unreadable = Path.join(found, "another")
	Path.write_bytes!(unreadable, "RO".to_utf8())?
	(tool, args) = if (Project.host_target!()? == X64Mingw) ("icacls", [Path.to_os_str(unreadable), "/deny", "*S-1-1-0:(RD)"]) else ("chmod", ["000", Path.to_os_str(unreadable)])
	run_quiet!(Bool.False, Script.command(tool), args, 0)?
	broken = executable.output!(["raw", "kept inputs", "found inputs", "-merge=1"], folder)?
	if broken.status == Exited(0) {
		return Err(StepFailed("a merge whose worker failed looked successful\n${tail(broken)}"))
	}
	if (Project.host_target!()? == X64Mingw) Ok({}) else engine_interrupt!(executable, folder)
}

## Ctrl-C reaches the engine and its worker at once. The engine must stop and
## report a failure. It must not take the worker's end for a crash of the input:
## a merge would leave that input out, and `-cleanse_crash` would write a result
## that nothing checked.
engine_interrupt! = |executable, folder| {
	for name in ["first", "second"] {
		Path.create_all!(Path.join(folder, name))?
	}
	Path.write_bytes!(Path.join(folder, "first/old"), "xx".to_utf8())?
	Path.write_bytes!(Path.join(folder, "second/new"), "ROCx".to_utf8())?
	Path.write_bytes!(Path.join(folder, "second/slow"), List.repeat('s', 6000))?
	merged = interrupted!(executable, folder, ["raw", "first", "second", "-merge=1", "-merge_control_file=merged"], "merged", "STARTED 2 ")?
	kept = Path.list!(Path.join(folder, "first"))?
	if merged.status == Exited(0) or kept.len() != 1 {
		return Err(StepFailed("an interrupted merge looked successful or changed its first folder\n${tail(merged)}"))
	}
	if Path.read_utf8!(Path.join(folder, "merged"))?.contains("STARTED 2 ") {
		return Err(StepFailed("an interrupted merge recorded the input it was reading as one that crashes"))
	}
	# Every byte after the first four can be replaced, two workers at most for
	# each, so the signal arrives long before the end.
	Path.write_bytes!(Path.join(folder, "crashing"), "ROC!".to_utf8().concat(List.repeat('x', 4000)))?
	cleansed = interrupted!(executable, folder, ["raw", "-cleanse_crash=1", "-exact_artifact_path=cleansed", "crashing"], "cleansed", "ROC! ")?
	if cleansed.status == Exited(0) or Path.exists!(Path.join(folder, "cleansed"))? {
		return Err(StepFailed("an interrupted -cleanse_crash looked successful or left a result\n${tail(cleansed)}"))
	}
	Ok({})
}

## Start the engine, and once `watched` contains `text` interrupt the process
## group that holds it and its workers, as a terminal does.
interrupted! = |executable, folder, args, watched, text| {
	child = executable.cmd(args.map(OsStr.from_str)).cwd(folder).stdout(Capture).stderr(Capture).manage_tree(Bool.True).spawn!().map_err(|err| StepFailed("the engine did not start: ${Str.inspect(err)}"))?
	path = Path.join(folder, watched)
	started = Monotonic.now!()
	var $reached = Bool.False
	while !$reached {
		$reached = Path.exists!(path)? and Str.from_utf8_lossy(Path.read_bytes!(path)?).contains(text)
		if !$reached {
			match child.poll!().map_err(|err| StepFailed("the engine was lost: ${Str.inspect(err)}"))? {
				Finished(output) => return Err(StepFailed("the engine ended before it could be interrupted\n${tail(output)}"))
				Running => {}
			}
			if started.elapsed!().is_gt(Duration.seconds(120)) {
				child.kill!().map_err(|err| StepFailed("the engine could not be stopped: ${Str.inspect(err)}"))?
				return Err(StepFailed("`${watched}` did not come to hold `${text}`"))
			}
			Sleep.millis!(20)?
		}
	}
	Cmd.call!("kill", ["-INT", "--", OsStr.from_str("-${child.pid().to_str()}")])?
	child.wait!().map_err(|err| StepFailed("the interrupted engine did not end: ${Str.inspect(err)}"))
}

## Coverage feedback finds the planted bug from an empty corpus within a fixed
## number of attempts, where random inputs would not. Without feedback, which a
## build without `--fuzz` never has, a campaign that finds nothing is
## inconclusive.
coverage_feedback! = |roc, item, work, directory| {
	executable = Script.command(Path.to_os_str(executable_path(work, item)))
	guided = executable.output!(["explore", "guided-corpus", "--runs=4000000", "--seed=1", "--report-dir=guided"], directory)?
	report : { exploration : { coverage_counters : U64, finding_kind : Str } }
	report = Json.parse(Path.read_utf8!(Path.join(directory, "guided/report.json"))?)?
	input = Path.read_bytes!(Path.join(directory, "guided/original-input.bin"))?
	if guided.status != Exited(1) or report.exploration.finding_kind != "roc_crash" or report.exploration.coverage_counters == 0 or input.take_first(4) != Str.to_utf8("ROC!") {
		return Err(StepFailed("exploration did not find the planted bug in 4000000 attempts\n${tail(guided)}"))
	}
	plain = Path.join(directory, "plain")
	run_quiet!(Bool.False, roc, ["build", Path.to_os_str(item.path), OsStr.from_str("--output=${Path.display(plain)}")], 0)?
	blind = Script.command(Path.to_os_str(plain)).output!(["explore", "blind-corpus", "--runs=1000", "--report-dir=blind"], directory)?
	blind_report : { outcome : Str, exploration : { attempted : U64, coverage_counters : U64 } }
	blind_report = Json.parse(Path.read_utf8!(Path.join(directory, "blind/report.json"))?)?
	if blind.status != Exited(1) or blind_report.outcome != "inconclusive" or blind_report.exploration.attempted == 0 or blind_report.exploration.coverage_counters != 0 {
		return Err(StepFailed("a campaign without coverage feedback was not inconclusive\n${tail(blind)}"))
	}
	Ok({})
}

## Exploration reaches every goal and keeps the first input to reach each:
## the witness replays to its goal, retains as a saved example, and a reduced
## corpus still reaches every goal. The goals are one more coverage module, of
## one counter each; libFuzzer prints its address after `[`, as `0x...` or, on
## Windows, as bare digits.
goal_witnesses! = |executable, directory, names| {
	explored = executable.output!(["explore", "goal-corpus", "--runs=200", "--report-dir=explored"], directory)?
	if explored.status != Exited(0) {
		return Err(StepFailed("exploration did not reach every goal\n${tail(explored)}"))
	}
	report : { format : Str, goals : { status : Str, inventory : List({ name : Str, first : { source : Str, input_path : Str } }) } }
	report = Json.parse(Path.read_utf8!(Path.join(directory, "explored/report.json"))?)?
	log = Path.read_utf8!(Path.join(directory, "explored/run.log"))?
	if report.format != "roc-star-quality/2" or report.goals.status != "reached" or report.goals.inventory.map(|goal| goal.name) != names {
		return Err(StepFailed("exploration reported the wrong goals"))
	}
	if !log.contains("Loaded 2 modules") or !log.contains(", ${names.len().to_str()} [") {
		return Err(StepFailed("the goals were not one coverage module of their own"))
	}
	var $index = 0.U64
	for goal in report.goals.inventory {
		witness = "explored/goals/goal-${$index.to_str()}.bin"
		if !Path.exists!(Path.join(directory, witness))? {
			return Err(StepFailed("the witness for ${goal.name} was not saved as ${witness}"))
		}
		replay_dir = "replay-${$index.to_str()}"
		if !replay_reaches!(executable, directory, witness, replay_dir)?.contains(goal.name) {
			return Err(StepFailed("the witness for ${goal.name} did not reach it on replay"))
		}
		$index = $index + 1
	}
	retained = executable.output!(["retain", "explored/goals/goal-0.bin", "--name=witness", "--output=retained"], directory)?
	if retained.status != Exited(0) or !Str.from_utf8_lossy(retained.stdout_bytes).contains("Fuzz.saved(") or Path.read_bytes!(Path.join(directory, "retained/witness.bin"))? != Path.read_bytes!(Path.join(directory, "explored/goals/goal-0.bin"))? {
		return Err(StepFailed("a goal witness was not retained as a saved example\n${tail(retained)}"))
	}
	reduced = executable.output!(["reduce-corpus", "goal-corpus", "reduced-corpus", "--report-dir=reduced"], directory)?
	if reduced.status != Exited(0) {
		return Err(StepFailed("reduce-corpus failed\n${tail(reduced)}"))
	}
	var $reached = []
	var $replays = 0.U64
	for path in Files.direct_files!(Path.join(directory, "reduced-corpus"))? {
		input = Path.display(path)
		$reached = $reached.concat(replay_reaches!(executable, directory, input, "reduced-replay-${$replays.to_str()}")?)
		$replays = $replays + 1
	}
	for name in names {
		if !$reached.contains(name) {
			return Err(StepFailed("the reduced corpus lost the goal ${name}"))
		}
	}
	Ok({})
}

## The goals one replayed input reached.
replay_reaches! = |executable, directory, input, report_dir| {
	replayed = executable.output!(["replay", OsStr.from_str(input), OsStr.from_str("--report-dir=${report_dir}")], directory)?
	if replayed.status != Exited(0) {
		return Err(StepFailed("replay of ${input} failed\n${tail(replayed)}"))
	}
	report : { examples : List({ goals_reached : List(Str) }) }
	report = Json.parse(Path.read_utf8!(Path.join(Path.join(directory, report_dir), "report.json"))?)?
	match report.examples {
		[example] => Ok(example.goals_reached)
		_ => Err(StepFailed("replay of ${input} reported no single input"))
	}
}

## Fuzz the target for the configured time. In a campaign the corpus outlives
## the run and each failure's input is kept.
fuzz_step! = |settings, item, work| {
	root = match settings.campaign {
		Ok(directory) => Path.absolute!(directory)?
		Err(NoValue) => work
	}
	_ = seed_path!(item, root)?
	base_args = ["run", Path.to_os_str(Path.join(Path.join(root, "corpus"), item.name)), OsStr.from_str("--time=${settings.max_total_time.to_str()}")]
	args = if (settings.verbose) base_args.append("--print-final-stats") else base_args
	report_dir = match settings.campaign {
		Ok(_) => {
			report_parent = Path.join(Path.join(root, "reports"), item.name)
			Path.create_all!(report_parent)?
			counter_path = Path.join(report_parent, "next-run")
			counter = if Path.is_file!(counter_path)? {
				U64.from_str(Script.trim(Path.read_utf8!(counter_path)?))?
			} else {
				0
			}
			Path.write_utf8!(counter_path, (counter + 1).to_str())?
			failures = Path.join(report_parent, "run-${counter.to_str()}")
			Path.create_all!(failures)?
			failures
		}
		Err(NoValue) => {
			Path.create_all!(Path.join(work, "fuzz-reports"))?
			Path.join(Path.join(work, "fuzz-reports"), item.name)
		}
	}
	full_args = args.append(OsStr.from_str("--report-dir=${Path.display(report_dir)}"))
	stated = expected_for(settings.outcomes, item.name)
	code = match stated {
		Ok(entry) => outcome_code(entry.fuzz.outcome)
		Err(_) => expected_code(item)
	}
	run_quiet!(settings.verbose, Script.command(Path.to_os_str(executable_path(work, item))), full_args, code)?
	match stated {
		Ok(entry) => require_report!(Path.join(report_dir, "report.json"), entry.fuzz)
		Err(_) => Ok({})
	}
}

seed_path! = |item, work| {
	directory : Path
	directory = Path.join(Path.join(work, "corpus"), item.name)
	Path.create_all!(directory)?
	path = Path.join(directory, "seed")
	Path.write_bytes!(path, item.seed)?
	Ok(path)
}

decode_hex = |encoded| {
	bytes = encoded.to_utf8()
	if bytes.len() % 2 != 0 {
		return Err(OddLengthSeedHex)
	}
	var $decoded = []
	var $index = 0
	while $index < bytes.len() {
		first = bytes.get($index)?
		second = bytes.get($index + 1)?
		$decoded = $decoded.append(hex_nibble(first)? * 16 + hex_nibble(second)?)
		$index = $index + 2
	}
	Ok($decoded)
}

hex_nibble = |byte|
	if (byte >= '0' and byte <= '9') Ok(byte - '0')
	else if (byte >= 'a' and byte <= 'f') Ok(byte - 'a' + 10)
	else Err(InvalidSeedHex(byte))

rebase = |item, path| TestCase.{ expected_failure: item.expected_failure, name: item.name, path, seed: item.seed, skip_fuzz: item.skip_fuzz, skip_seed: item.skip_seed }
