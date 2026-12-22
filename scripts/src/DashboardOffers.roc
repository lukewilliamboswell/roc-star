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
			other => Err(UnknownOutcome(other))
		}
		"show" | "minimize" | "retain" => Ok(0)
		other => Err(UnknownOutcome("action ${other}"))
	}

	## A script that runs the text as someone would who pasted it, and ends
	## with its exit code.
	script : Command -> { name : Str, source : Str }
	script = |command| if command.shell == "powershell" {
		# Windows PowerShell reads a file without this mark in the ANSI code page.
		{ name: "command.ps1", source: "\u(FEFF)${command.text}\nexit $LASTEXITCODE\n" }
	} else {
		{ name: "command.sh", source: "${command.text}\n" }
	}

	## The shells to run a command in. The two PowerShells pass quotes to a
	## program differently, so a quoted command must work in both.
	shells : Command, List(Str) -> List(Str)
	shells = |command, power_shells| if (command.shell == "powershell") power_shells else ["sh"]

	arguments : Str, Str -> List(Str)
	arguments = |shell, path| if (shell == "sh") [path] else ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", path]

	## The machines in tests/dashboard/checks.roc that a reader would write in
	## place of the name a snippet asks for.
	machines : List((Str, Str))
	machines = [
		("one worker holds the lock", "safe_lock"),
		("two workers race", "racing_lock"),
		("count to six", "counter"),
		("count four states", "counter"),
		("rules catch a race", "racing_mutant.machine"),
		("rules miss a slow leaver", "lingering_mutant.machine"),
	]

	## The fixture with the snippet pasted at its end.
	filled : Str, Snippet -> Try(Str, [NoMachineFor(Str), UnknownPlaceholder(Str)])
	filled = |source, snippet| {
		text = if snippet.text.contains("your_machine") {
			(_, machine) = DashboardOffers.machines.find_first(|(target, _)| target == snippet.target).map_err(|_| NoMachineFor(snippet.target))?
			snippet.text.replace_each("your_machine", machine)
		} else {
			snippet.text
		}
		if text.contains("your_") {
			Err(UnknownPlaceholder(text))
		} else {
			Ok("${source}\n${text}\n")
		}
	}
}

offer : Str, Str, Str -> DashboardOffers.Command
offer = |shell, action, outcome| { page: "p", shell, action, outcome, text: "x --target='a b'" }

## expected_exit wants a replay of a failing input to fail again.
expect DashboardOffers.expected_exit(offer("sh", "replay", "finding")) == Ok(1)

## expected_exit wants a replay of a passing input to pass.
expect DashboardOffers.expected_exit(offer("sh", "replay", "passed")) == Ok(0)

## expected_exit wants a failing input to be shown without failing.
expect DashboardOffers.expected_exit(offer("sh", "show", "finding")) == Ok(0)

## expected_exit wants a check that could not run to end with 2.
expect DashboardOffers.expected_exit(offer("sh", "rerun", "error")) == Ok(2)

## expected_exit refuses to guess.
expect DashboardOffers.expected_exit(offer("sh", "replay", "unknown")) == Err(UnknownOutcome("unknown"))

## script leaves the command as it was offered.
expect DashboardOffers.script(offer("sh", "show", "passed")).source == "x --target='a b'\n"

## script passes on the exit code in PowerShell.
expect Script.ends_with(DashboardOffers.script(offer("powershell", "show", "passed")).source, "x --target='a b'\nexit $LASTEXITCODE\n")

## filled puts the machine of the snippet's target in place of the name.
expect DashboardOffers.filled("app", { page: "p", target: "count to six", text: "expect your_machine" }) == Ok("app\nexpect counter\n")

## filled refuses a name nobody has explained.
expect DashboardOffers.filled("app", { page: "p", target: "count to six", text: "expect your_claim" }) == Err(UnknownPlaceholder("expect your_claim"))
