#!/usr/bin/env roc-stable
app [main!] {
	ansi: "https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	roc: "0.1.0",
}

import cli.OsStr
import cli.Path
import cli.Stdout
import src/Promises
import src/Script

## Look for what users rely on and tests/behaviours.json does not name. With
## `--list`, print each such thing.
main! = |args| {
	checked = Promises.check!(Path.utf8("."))?
	if args.map(OsStr.display).contains("--list") {
		for item in checked.inventory {
			Stdout.line!(item)?
		}
	}
	for problem in checked.problems {
		Stdout.line!(problem)?
	}
	Script.require!(checked.problems.is_empty(), "tests/behaviours.json does not fit the source. How to add a promise: docs/development.adoc#behaviour-tests")?
	Script.pass!("${checked.inventory.len().to_str()} things a user relies on are named in tests/behaviours.json; ${checked.untested.to_str()} promises there have no test")
}
