import Script

## The commands and Roc snippets the dashboard offers, as
## `tests/dashboard/browser.mjs` lists them, and how to run each unchanged.
DashboardOffers := [].{
	Command : { page : Str, shell : Str, action : Str, outcome : Str, text : Str }

	Snippet : { page : Str, target : Str, text : Str }

	## The exit code a command must end with, given what the recording says
	## about its subject. A command that repeats a check exits like the check.
	expected_exit : Command -> Try(I32, [UnknownOutcome(Str)])
	expected_exit = |command| match command.action {
		"replay" | "rerun" => match command.outcome {
			"passed" | "verified" | "improved" | "passed_bounded" => Ok(0)
			"finding" | "inconclusive" => Ok(1)
			"error" => Ok(2)
			# Nothing failed, and the status is no pass either: the report says which.
			"nothing_to_check" => Ok(0)
			other => Err(UnknownOutcome(other))
		}
		"show" | "minimize" | "retain" => Ok(0)
		other => Err(UnknownOutcome("action ${other}"))
	}

	## What makes a command different to a shell and to the program: the shell,
	## the action and how it must end, the kind of check, the options, and what
	## its text needs quoting for. Names, ids and paths of one shape differ
	## only in letters.
	shape : Command -> Str
	shape = |command| {
		words = command.text.split_on(" ")
		options = words.keep_if(|word| word.contains("--")).map(|word| (word.split_first("=").map_ok(|p| p.before) ?? word).replace_each("'", "").replace_each("\"", ""))
		traits = [
			("quote", command.text.contains("''") or command.text.contains("'\\''")),
			("double", command.text.contains("\"")),
			("unicode", command.text.to_utf8().any(|byte| byte >= 128)),
			# A quoted word that goes on after a space.
			("space", words.any(|word| word.contains("'--") and !Script.ends_with(word, "'"))),
		]
		Str.join_with([command.shell, command.action, command.outcome, command.page.split_on(" ").first() ?? ""].concat(options).concat(traits.keep_if(|(_, present)| present).map(|(name, _)| name)), " ")
	}

	## The first command of each shape.
	one_of_each_shape : List(Command) -> List(Command)
	one_of_each_shape = |commands| commands.fold(
		{ seen: [], kept: [] },
		|state, command| {
			own = DashboardOffers.shape(command)
			if state.seen.contains(own) {
				state
			} else {
				{ seen: state.seen.append(own), kept: state.kept.append(command) }
			}
		},
	).kept

	## A script that runs the text as someone would who pasted it, and ends
	## with its exit code. A search ends after the time the recording gave it,
	## and not after the minute that is the default: a longer one would check
	## the search again, and not the command.
	script : Command -> { name : Str, source : Str }
	script = |command| {
		text = if ["rerun", "minimize"].contains(command.action) {
			"${command.text} ${DashboardOffers.search_time}"
		} else {
			command.text
		}
		if command.shell == "powershell" {
			# Windows PowerShell reads a file without this mark in the ANSI code page.
			{ name: "command.ps1", source: "\u(FEFF)${text}\nexit $LASTEXITCODE\n" }
		} else {
			{ name: "command.sh", source: "${text}\n" }
		}
	}

	## How long the suite of the fixture and the commands search.
	search_time : Str
	search_time = "--time=5"

	## The shells to run a command in. The two PowerShells pass quotes to a
	## program differently, so a quoted command must work in both.
	shells : Command, List(Str) -> List(Str)
	shells = |command, power_shells| if (command.shell == "powershell") power_shells else ["sh"]

	arguments : Str, Str -> List(Str)
	arguments = |shell, path| if (shell == "sh") [path] else ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", path]

	## The names in tests/dashboard/checks.roc that a reader would write in
	## place of the one a snippet asks for.
	names : List((Str, Str))
	names = [
		("every byte is below 200", "below_200"),
		("two bytes add up to a byte", "adds_up"),
		# Its first claim takes a byte too.
		("claims that compare a byte", "below_200"),
		("one worker holds the lock", "safe_lock"),
		("two workers race", "racing_lock"),
		("count to six", "counter"),
		("count four states", "counter"),
		("rules catch a race", "racing_mutant.machine"),
		("rules miss a slow leaver", "lingering_mutant.machine"),
	]

	## The functions to run a test with, and whether it passes. A test holds
	## one input: a function that is right for it and wrong for the next one
	## passes.
	runs : List({ target : Str, function : Str, passes : Bool })
	runs = [
		{ target: "every byte is below 200", function: "below_200", passes: Bool.False },
		{ target: "every byte is below 200", function: "up_to_200", passes: Bool.True },
		{ target: "two bytes add up to a byte", function: "adds_up", passes: Bool.False },
	]

	## The fixture with the snippet pasted at its end.
	filled : Str, Snippet -> Try(Str, [NoNameFor(Str), UnknownPlaceholder(Str)])
	filled = |source, snippet| DashboardOffers.filled_with(DashboardOffers.names, source, snippet)

	filled_with : List((Str, Str)), Str, Snippet -> Try(Str, [NoNameFor(Str), UnknownPlaceholder(Str)])
	filled_with = |names_for, source, snippet| {
		text = ["your_machine", "your_claim"].fold(
			Ok(snippet.text),
			|held, placeholder| {
				so_far = held?
				if so_far.contains(placeholder) {
					(_, name) = names_for.find_first(|(target, _)| target == snippet.target).map_err(|_| NoNameFor(snippet.target))?
					Ok(so_far.replace_each(placeholder, name))
				} else {
					Ok(so_far)
				}
			},
		)?
		if text.contains("your_") {
			Err(UnknownPlaceholder(text))
		} else {
			Ok("${source}\n${text}\n")
		}
	}
}

offer : Str, Str, Str -> DashboardOffers.Command
offer = |shell, action, outcome| { page: "p", shell, action, outcome, text: "x --target='a b'" }

## script limits only a command that searches, and leaves its text as it is.
expect DashboardOffers.script(offer("sh", "rerun", "finding")).source == "x --target='a b' --time=5\n"
	and DashboardOffers.script(offer("sh", "replay", "finding")).source == "x --target='a b'\n"

## expected_exit wants a replay of a failing input to fail again.
expect DashboardOffers.expected_exit(offer("sh", "replay", "finding")) == Ok(1)

## expected_exit wants a replay of a passing input to pass.
expect DashboardOffers.expected_exit(offer("sh", "replay", "passed")) == Ok(0)

## expected_exit wants a failing input to be shown without failing.
expect DashboardOffers.expected_exit(offer("sh", "show", "finding")) == Ok(0)

## expected_exit wants a check that could not run to end with 2.
expect DashboardOffers.expected_exit(offer("sh", "rerun", "error")) == Ok(2)

## expected_exit wants a check with nothing to check not to fail.
expect DashboardOffers.expected_exit(offer("sh", "rerun", "nothing_to_check")) == Ok(0)

## expected_exit refuses to guess.
expect DashboardOffers.expected_exit(offer("sh", "replay", "unknown")) == Err(UnknownOutcome("unknown"))

## one_of_each_shape drops a command that differs only in a name.
expect {
	of = |text| { ..offer("sh", "show", "finding"), text }
	DashboardOffers.one_of_each_shape([of("x show '--target=a b' --witness=1"), of("x show '--target=c d' --witness=2")]).len() == 1
}

## one_of_each_shape keeps a command that needs other quotes, has other
## options, ends differently or is for another shell.
expect {
	of = |text| { ..offer("sh", "show", "finding"), text }
	different = [
		of("x show --target=a"),
		of("x show '--target=a b'"),
		of("x show '--target=a'\\''s b'"),
		of("x show '--target=a \"b\"'"),
		of("x show '--target=ä b'"),
		of("x show '--target=a b' --witness=1"),
		{ ..of("x show --target=a"), outcome: "passed" },
		{ ..of("x show --target=a"), shell: "powershell" },
		{ ..of("x show --target=a"), page: "fuzz \"a\"" },
	]
	DashboardOffers.one_of_each_shape(different) == different
}

## script leaves the command as it was offered.
expect DashboardOffers.script(offer("sh", "show", "passed")).source == "x --target='a b'\n"

## script passes on the exit code in PowerShell.
expect Script.ends_with(DashboardOffers.script(offer("powershell", "show", "passed")).source, "x --target='a b'\nexit $LASTEXITCODE\n")

## filled puts the machine of the snippet's target in place of the name.
expect DashboardOffers.filled("app", { page: "p", target: "count to six", text: "expect your_machine" }) == Ok("app\nexpect counter\n")

## filled refuses a name nobody has explained.
expect DashboardOffers.filled("app", { page: "p", target: "count to six", text: "expect your_rule" }) == Err(UnknownPlaceholder("expect your_rule"))
