#!/usr/bin/env roc-stable
app [main!] {
	ansi: "https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	roc: "0.1.0",
}

import cli.Path
import src/Script
import src/Files

main! = |_args| {
	check_promises!()?
	stable = Script.roc_stable!()?
	roc = Script.roc!()?
	check_tooling!(stable)?
	(Script.roc_stable!()?).run!(["scripts/test_quality.roc"])?
	check_platform!(roc)?
	check_fuzz_targets!()?
	check_worktree!()?
	Script.pass!("Repository checks completed successfully.")
}

## This is first, and needs no linker input: it takes seconds, and no other
## failure can hide it.
check_promises! = || {
	Script.info!("CHECK", "Looking for what users rely on and no behaviour test names")?
	Script.command("zig").run!(["run", "src/promises.zig", "-lc"])
}

check_tooling! = |stable| {
	Script.info!("CHECK", "Formatting, tests, and compilation for repository tooling")?
	(Script.roc_stable!()?).run!(["scripts/tooling_integration_tests.roc"])?
	script_files = Files.roc_files!("scripts")?
	stable.run!(["fmt", "--check"].concat(script_files.map(Path.to_os_str)))?
	for test_file in ["scripts/tooling_tests.roc", "scripts/check_supply_chain.roc", "scripts/render_release_notes.roc"] {
		stable.run!(["test", test_file])?
	}
	app_files = Files.direct_files!("scripts")?.keep_if(|path| Path.ext(path).map_ok(Path.display) == Ok("roc"))
	for path in app_files {
		stable.run!(["check", Path.to_os_str(path)])?
	}
	(Script.roc_stable!()?).run!(["scripts/check_supply_chain.roc"])?
	Script.command("roc-policy").run!(["check-pins", "--root", ".", "--blueprint", "Blueprint.roc", "--scripts-dir", "scripts", "--exclude", ".claude/**"])
}

check_platform! = |roc| {
	Script.info!("CHECK", "Formatting, type-checking and testing the platform with the pinned Roc release")?
	roc.run!(["fmt", "--check", "platform", "examples", "tests", "trophy-case"])?
	roc.run!(["check", "platform/main.roc"])?
	roc.run!(["check", "platform/checker.roc"])?
	# One run on the root covers the expects of every module it imports.
	roc.run!(["test", "platform/main.roc"])?
	# Tests that use only what the platform exposes live outside it, so that
	# an application's `roc test` does not run them.
	roc.run!(["test", "tests/model/main.roc"])?
	# Machines that check the suite's own recording, and an app's.
	roc.run!(["test", "tests/trace/main.roc"])?
	roc.run!(["test", "tests/solve/main.roc"])?
	roc.run!(["test", "tests/solve/LratTests.roc"])?
	roc.run!(["test", "tests/solve/proofs/main.roc"])?
	# The solver against brute force, through the internal modules that
	# platform/solver.roc exposes to this root alone.
	roc.run!(["test", "tests/solve/validate/main.roc"])?
	check_compiler_contracts!()
}

## Positive controls and negative compiler rejection contracts (compiler
## repros and compile-time DSL rejections) checked through the pinned
## release-package utility against the pinned compiler.
check_compiler_contracts! = || {
	Script.info!("CHECK", "Compiler rejection contracts in tests/compiler-contracts.json")?
	Script.command("release-package").run!(["check-compiler-contracts", "tests/compiler-contracts.json", "--output", ".tmp/compiler-contracts"])
}

check_fuzz_targets! = || {
	Script.info!("CHECK", "Type-checking every fuzz target in tests/targets.json")?
	(Script.roc_stable!()?).run!(["scripts/test_targets.roc", "--operation", "check"])
}

check_worktree! = || {
	Script.info!("CHECK", "Looking for whitespace errors in the Git diff")?
	Script.command("git").run!(["diff", "--check"])
}
