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
			trace_facts = build!(temporary, "tests/targets/fixtures/traceFacts.roc", "trace-facts")?
			trace_queries!(temporary, trace_facts)?
			hidden_steps!(temporary, trace_facts)?
			Ok({})
		},
	)?
	Script.pass!("Models and recordings that tested nothing said so.")
}

idle_models! = |temporary| {
	binary = build!(temporary, "tests/targets/fixtures/idleModels.roc", "idle-models")?
	no_step = "No step was taken, so no rule was tested"
	dead_guard = "An action can never happen: no state that the rules allow satisfies its guard"
	not_reached = "No run from `init` ever takes action 1 (Wrap): every state that a run can reach was visited."
	beyond_byte = "A state of the walk enables 257 events, and a byte can choose only the first 256 of them."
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
		("bmc-dead-guard", 1, "bmc-dead-guard: failed\n  ${dead_guard}\n", ""),
		("proof-tested", 0, "proof-tested: passed\n", ""),
		("proof-no-action", 1, "proof-no-action: inconclusive\n  ${no_step}\n", ""),
		("proof-no-step", 1, "proof-no-step: inconclusive\n  ${no_step}\n", ""),
		("proof-unreached-guard", 0, "proof-unreached-guard: passed\n", not_reached),
		("proof-chain", 0, "proof-chain: passed\n", ""),
		("proof-dead-guard", 1, "proof-dead-guard: failed\n  ${dead_guard}\n", ""),
		("k-proof-tested", 0, "k-proof-tested: passed\n", ""),
		("k-proof-no-action", 1, "k-proof-no-action: inconclusive\n  ${no_step}\n", ""),
		("k-proof-no-step", 1, "k-proof-no-step: inconclusive\n  ${no_step}\n", ""),
		("k-proof-unreached-guard", 0, "k-proof-unreached-guard: passed\n", not_reached),
		("k-proof-chain", 0, "k-proof-chain: passed\n", ""),
		("k-proof-dead-guard", 1, "k-proof-dead-guard: failed\n  ${dead_guard}\n", ""),
		("walk-256", 0, "walk-256: passed\n", ""),
		("walk-257", 0, "walk-257: passed\n", "Limit: ${beyond_byte}"),
	] {
		output = binary.output!([OsStr.from_str("--target=${name}"), "check"], temporary)?
		require!(name, output, code, [stdout], [also])?
	}
	for name in ["proof-tested", "proof-chain", "k-proof-tested", "k-proof-chain", "walk-256"] {
		full = binary.output!([OsStr.from_str("--target=${name}"), "check", "--agent"], temporary)?
		require!("an agent's report of ${name}", full, 0, [], [])?
		said = "${Str.from_utf8_lossy(full.stdout_bytes)}${Str.from_utf8_lossy(full.stderr_bytes)}"
		if said.contains("No run from `init`") or said.contains(" can choose only the first 256") {
			return Err(CheckFailed("${name} has nothing left out, but says so:\n${said}"))
		}
	}
	wide = binary.output!(["--target=walk-257", "check", "--agent"], temporary)?
	require!("an agent's report of walk-257", wide, 0, [], ["walk_events_beyond_byte", beyond_byte])?
	explored = binary.output!(["--target=walk-257", "run", "--runs=200"], temporary)?
	require!("exploring walk-257", explored, 0, ["walk-257: passed\n"], ["Limit: ${beyond_byte}"])?
	# Both walks start with the byte 255 as a declared example. The number of
	# choices is fixed in every state, so a short search exercises the warning.
	suite = binary.output!(["suite", "--only=model,fuzz", "--runs=200", "--db=idle.sqlite"], temporary)?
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
			"[verified] model_explore proof-tested:",
			"[inconclusive] model_explore proof-no-action:",
			"[inconclusive] model_explore proof-no-step:",
			"[finding] model_explore proof-dead-guard:",
			"[inconclusive] model_explore k-proof-no-step:",
			"[inconclusive] model_mutants idle-mutant: 0/1 killed",
			"[inconclusive] model_mutants idle-baseline: baseline does not pass",
			"[verified] fuzz walk-256:",
			"[verified/caveat] fuzz walk-257:",
			"can stop for good after Send, Ack",
			not_reached,
			beyond_byte,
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
			"\"code\": \"action_not_reached\"",
			"\"code\": \"walk_events_beyond_byte\"",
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
trace_queries! = |temporary, binary| {
	capture = Path.join(Env.cwd!()?, "examples/cartTrace/capture.sqlite")
	validate! = |target, name, sql| binary.output!(["validate", Path.to_os_str(capture), OsStr.from_str("--target=${target}"), OsStr.from_str("--query=${sql}"), OsStr.from_str("--report-dir=${name}")], temporary)
	select = "SELECT seq, phase FROM trace WHERE name = 'turn'"
	goals = "no recording reached any of the target's goals"

	ordered = validate!("turns", "ordered", "${select} ORDER BY seq")?
	require!("an ordered query", ordered, 0, ["capture: passed\n"], ["the query read 18 rows of 28 records", "reached 1 of 1 goals"])?
	one_row = validate!("turns", "one-row", "SELECT seq, phase FROM trace WHERE seq = 3")?
	require!("a query of one row", one_row, 0, ["capture: passed\n"], ["the query read 1 row of 28 records"])?

	unordered = validate!("turns", "unordered", select)?
	require!("a query without an order", unordered, 2, [], ["capture: error\n  the query has no ORDER BY of its own", "such as ORDER BY seq"])?
	inner = validate!("turns", "inner", "SELECT * FROM (${select} ORDER BY seq)")?
	require!("a query ordered inside", inner, 2, [], ["the query has no ORDER BY of its own"])?
	tied = validate!("turns", "tied", "${select} ORDER BY name")?
	require!("a query whose rows tie", tied, 2, [], ["capture: error\n  ", "does not fix the order of its rows", "differ from row 1 on"])?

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

## A message lost on the way is in no recording. A target that says so accepts
## the run and shows what it supposed; it still rejects a wrong run, and a
## search that reached a limit decides nothing.
hidden_steps! = |temporary, binary| {
	capture = Path.join(Env.cwd!()?, "examples/cartTrace/capture.sqlite")
	validate! = |target, name, events, more| {
		rows = events.map_with_index(|(what, id), at| "SELECT ${(at + 1).to_str()} AS seq, '${what}' AS name, ${id} AS id")
		sql = "SELECT * FROM (${Str.join_with(rows, " UNION ALL ")}) ORDER BY seq"
		binary.output!(["validate", Path.to_os_str(capture), OsStr.from_str("--target=${target}"), OsStr.from_str("--query=${sql}"), OsStr.from_str("--report-dir=${name}")].concat(more), temporary)
	}
	clean = [("send", "1"), ("deliver", "1")]
	lossy = [("send", "1"), ("send", "1"), ("deliver", "1")]
	twice = [("send", "1"), ("send", "1"), ("deliver", "1"), ("send", "1"), ("deliver", "1")]
	full = "Refused({ at: 1, why: \"the link is full\" })"

	needless = validate!("lossy-link", "hidden-clean", clean, [])?
	require!("a run without a loss", needless, 0, ["capture: passed\n"], ["It needed no hidden step"])?
	strict = validate!("link", "hidden-strict", lossy, [])?
	require!("a loss that no target expects", strict, 1, [], ["capture: failed\n", full])?
	explained = validate!("lossy-link", "hidden-lossy", lossy, [])?
	require!("a loss that the target expects", explained, 0, ["capture: passed\n"], ["allowed only with 1 hidden step", "Without it: recording rejected: ${full}", "1 accepted only with hidden steps"])?
	agent = validate!("lossy-link", "hidden-agent", lossy, ["--agent"])?
	require!("an agent's report of the loss", agent, 0, [], ["verdict: passed (exit 0)", "allowed only with 1 hidden step"])?
	wrong = validate!("lossy-link", "hidden-wrong", twice, [])?
	require!("a second delivery beside a loss", wrong, 1, [], ["capture: failed\n", "a message is delivered once", "at: 4"])?
	endless = validate!("endless-link", "hidden-endless", lossy, [])?
	require!("hidden steps without end", endless, 1, [], ["capture: inconclusive\n  recording inconclusive: before event 0 of 3 events more than 10 hidden steps still lead to new states", "0 accepted, 0 rejected, 0 incomplete, 0 unreadable, 1 inconclusive"])?
	again = binary.output!(["replay", "hidden-endless/recordings/0001-capture.recording", "--target=endless-link"], temporary)?
	require!("the undecided recording, replayed", again, 1, [], ["endless-link: inconclusive\n"])?

	# The same recording as a target's example.
	decided = binary.output!(["--target=lossy-link", "check"], temporary)?
	require!("the loss as an example", decided, 0, ["lossy-link: passed\n"], [])?
	undecided = binary.output!(["--target=endless-link", "check"], temporary)?
	require!("an example that a limit left undecided", undecided, 1, [], ["endless-link: inconclusive\n  example a lost message: recording inconclusive: "])?
	suite = binary.output!(["suite", "--target=endless-link", "--db=hidden.sqlite"], temporary)?
	require!("a suite with that example", suite, 1, [], ["[inconclusive] fuzz endless-link:"])?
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
