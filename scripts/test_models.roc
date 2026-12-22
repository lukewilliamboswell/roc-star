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
			Ok({})
		},
	)?
	Script.pass!("Every model that tested nothing said so.")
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
