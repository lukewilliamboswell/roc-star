#!/usr/bin/env roc-stable
app [main!] {
	ansi: "https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	roc: "0.1.0",
}

import cli.Env
import cli.OsStr
import cli.Path
import src/Script

## Build models that test nothing beside twins that test something, and check
## what the real command says of each: its verdict, its exit status, its
## reason, and what the suite records.
main! = |_args| {
	Env.with_temp_dir!(
		|temporary| {
			idle_models!(temporary)?
			trace_queries!(temporary)?
			Ok({})
		},
	)?
	Script.pass!("Models and recordings that tested nothing said so.")
}

idle_models! = |temporary| {
	binary = build!(temporary, "tests/targets/fixtures/idleModels.roc", "idle-models")?
	no_step = "No step was taken, so no rule was tested"
	for (name, code, stdout, also) in [
		("tested", 0, "tested: passed\n", ""),
		("no-step", 1, "no-step: inconclusive\n  ${no_step}\n", ""),
		("no-depth", 1, "no-depth: inconclusive\n  ${no_step}\n", ""),
		("no-trigger", 1, "no-trigger: inconclusive\n  Rule `a lost message is sent again` was not tested, because its trigger never held\n", ""),
		("trigger-not-seen", 0, "trigger-not-seen: passed\n", "did not cover every state"),
		("can-stop", 0, "can-stop: passed\n", "can stop for good after Send, Ack"),
		("bmc-tested", 0, "bmc-tested: passed\n", "did not cover every state"),
		("bmc-stops-early", 0, "bmc-stops-early: passed\n", "did not cover every state"),
		("bmc-no-step", 1, "bmc-no-step: inconclusive\n  ${no_step}\n", ""),
		("bmc-dead-guard", 1, "bmc-dead-guard: failed\n  An action can never happen: no state that the rules allow satisfies its guard\n", ""),
	] {
		output = binary.output!([OsStr.from_str("--target=${name}"), "check"], temporary)?
		require!(name, output, code, [stdout], [also])?
	}
	suite = binary.output!(["suite", "--db=idle.sqlite"], temporary)?
	require!(
		"the suite of idle models",
		suite,
		1,
		[],
		[
			"[verified] model_explore tested:",
			"[inconclusive] model_explore no-step:",
			"[inconclusive] model_explore no-depth:",
			"[inconclusive] model_explore no-trigger:",
			"[passed_bounded/caveat] model_explore trigger-not-seen:",
			"[verified] model_explore can-stop:",
			"[passed_bounded/caveat] model_explore bmc-stops-early:",
			"[inconclusive] model_explore bmc-no-step:",
			"[finding] model_explore bmc-dead-guard:",
			"[inconclusive] model_mutants idle-mutant: 0/1 killed",
			"[inconclusive] model_mutants idle-baseline: baseline does not pass",
			"can stop for good after Send, Ack",
		],
	)?
	recorded = binary.output!(["report", "idle.sqlite", "--format=json"], temporary)?
	require!(
		"the recording of idle models",
		recorded,
		0,
		[],
		[
			"\"code\": \"no_step_taken\"",
			"\"code\": \"trigger_never_held\"",
			"\"verdict\": \"Vacuous\"",
			"\"verdict\": \"vacuous\"",
			"\"verdict\": \"VacuousAction\"",
			"\"outcome\": \"Inconclusive\"",
		],
	)?
	Ok({})
}

## A verdict on a recording depends on the order of its rows and on which
## records the query read.
trace_queries! = |temporary| {
	binary = build!(temporary, "tests/targets/fixtures/traceFacts.roc", "trace-facts")?
	capture = Path.join(Env.cwd!()?, "examples/cartTrace/capture.sqlite")
	validate! = |target, name, sql| binary.output!(["validate", Path.to_os_str(capture), OsStr.from_str("--target=${target}"), OsStr.from_str("--query=${sql}"), OsStr.from_str("--report-dir=${name}")], temporary)
	select = "SELECT seq, phase FROM trace WHERE name = 'turn'"
	goals = "no recording reached any of the target's goals"

	ordered = validate!("turns", "ordered", "${select} ORDER BY seq")?
	require!("an ordered query", ordered, 0, ["capture: passed\n"], ["the query read 18 rows of 28 records", "reached 1 of 1 goals"])?
	one_row = validate!("turns", "one-row", "SELECT seq, phase FROM trace WHERE seq = 3")?
	require!("a query of one row", one_row, 0, ["capture: passed\n"], ["the query read 1 row of 28 records"])?

	unordered = validate!("turns", "unordered", select)?
	require!("a query without an order", unordered, 2, ["capture: error\n  the database could not be read\n"], ["the query has no ORDER BY of its own", "such as ORDER BY seq"])?
	inner = validate!("turns", "inner", "SELECT * FROM (${select} ORDER BY seq)")?
	require!("a query ordered inside", inner, 2, [], ["the query has no ORDER BY of its own"])?
	tied = validate!("turns", "tied", "${select} ORDER BY name")?
	require!("a query whose rows tie", tied, 2, ["capture: error\n  the database could not be read\n"], ["does not fix the order of its rows", "differ from row 1 on"])?

	# Only the first record of a turn: the rules hold, and no turn ends.
	idle = validate!("turns", "no-goal", "${select} AND seq = 1")?
	require!("a recording that reached no goal", idle, 1, ["capture: inconclusive\n  The rules held, but ${goals}, so they were hardly tested\n"], ["the query read 1 row of 28 records", "Inconclusive: "])?
	agent = binary.output!(["validate", Path.to_os_str(capture), "--target=turns", OsStr.from_str("--query=${select} AND seq = 1"), "--report-dir=no-goal-agent", "--agent"], temporary)?
	require!("an agent's report of it", agent, 1, [], ["verdict: inconclusive (exit 1)", goals, "the query read 1 row of 28 records"])?

	synced = validate!("turns-from-row-1", "synced", "${select} ORDER BY seq")?
	require!("a recording checked from its first row", synced, 0, ["capture: passed\n"], ["Its start state was read from row 1"])?
	broken = validate!("turns", "broken", "${select} AND seq <> 3 ORDER BY seq")?
	require!("a turn that begins inside another", broken, 1, [], ["capture: failed\n", "one turn at a time"])?
	Ok({})
}

build! = |temporary, fixture, name| {
	binary = Path.join(temporary, "${name}.exe")
	Script.roc!()?.run!(["build", "--fuzz", OsStr.from_str(fixture), OsStr.from_str("--output=${Path.display(binary)}")])?
	Ok(Script.command(Path.to_os_str(binary)))
}

## Require an exit status, the whole text of a stream, and texts that one of
## the streams must hold.
require! = |what, output, code, exact, contained| {
	stdout = Str.from_utf8_lossy(output.stdout_bytes)
	stderr = Str.from_utf8_lossy(output.stderr_bytes)
	said = "${stdout}\n${stderr}"
	if output.status != Exited(code) {
		return Err(CheckFailed("${what}: expected exit status ${code.to_str()}\n${said}"))
	}
	for wanted in exact {
		if stdout != wanted {
			return Err(CheckFailed("${what}: expected stdout\n${wanted}\nbut got\n${said}"))
		}
	}
	for wanted in contained {
		if !said.contains(wanted) {
			return Err(CheckFailed("${what}: did not say ${wanted}\n${said}"))
		}
	}
	Ok({})
}
