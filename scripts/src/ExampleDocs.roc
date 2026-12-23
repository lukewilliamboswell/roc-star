import cli.Path
import RocSource
import Script

## What the examples say about themselves: the commands in their opening
## comments, what those print, and the bug each one invites the reader to try.
## tests/examples.json records it, and `problems` compares the two.
ExampleDocs := [].{

	## `stdout` is compared exactly. `prints` lists text that must appear on
	## either stream, for a command whose output varies. `nested` is how many
	## round brackets must stand inside each other on standard output.
	Command : { run : Str, stdout : Try(Str, [Missing]), prints : Try(List(Str), [Missing]), nested : Try(U64, [Missing]), attempts : Try(U64, [Missing]) }

	## `find` occurs once in `file`, beside the example. The comment contains
	## every part in `named`, and every text in `prints`.
	Bug : { file : Str, find : Str, replace : Str, named : List(Str), still_passes : List(Str), caught_by : Str, exit_code : I32, prints : List(Str), attempts : Try(U64, [Missing]) }

	Example : { path : Str, commands : List(Command), bug : Bug }

	load! : Path => Try(List(Example), _)
	load! = |root| {
		inventory : { schema : U64, examples : List(Example) }
		inventory = Json.parse(Path.read_utf8!(Path.join(root, "tests/examples.json"))?).map_err(|err| InvalidExamplesInventory(err))?
		if (inventory.schema == 1) Ok(inventory.examples) else Err(InvalidExamplesInventory(UnknownSchema))
	}

	## The comment lines between the app header and the first import, without
	## their `# `.
	opening_comment : Str -> List(Str)
	opening_comment = |source| {
		var $lines = []
		for line in split_lines(source) {
			if Script.starts_with(line, "import ") {
				return $lines
			}
			if Script.starts_with(line, "#") {
				$lines = $lines.append(drop(line, if (Script.starts_with(line, "# ")) 2 else 1))
			}
		}
		$lines
	}

	## The indented commands of an opening comment. Two spaces end a command
	## and start the remark beside it.
	commands : List(Str) -> List(Str)
	commands = |comment| comment.keep_if(|line| Script.starts_with(line, "    roc ") or Script.starts_with(line, "    ./")).map(|line| Str.split_on(drop(line, 4), "  ").first() ?? "")

	## A comment as one line of text, so that a wrapped quotation still matches.
	prose : List(Str) -> Str
	prose = |lines| Str.join_with(Str.split_on(Str.join_with(lines, " "), " ").keep_if(|word| !word.is_empty()), " ")

	## Where the record and the comment of an example disagree.
	problems : Example, Str -> List(Str)
	problems = |example, source| {
		comment = ExampleDocs.opening_comment(source)
		text = ExampleDocs.prose(comment)
		written = ExampleDocs.commands(comment)
		# The comment may also give the command that shows the bug.
		recorded = example.commands.map(|command| command.run)
		with_bug = recorded.append(example.bug.caught_by)
		var $found = []
		if written != recorded and written != with_bug {
			$found = $found.append("the comment runs ${Str.inspect(written)}, and tests/examples.json has ${Str.inspect(recorded)}")
		}
		for command in example.commands {
			unstated = !stated(command.stdout) and !stated(command.prints) and command.nested == Err(Missing)
			if unstated and !Script.starts_with(command.run, "roc ") and !ExampleDocs.serves(command.run) {
				$found = $found.append("nothing says what `${command.run}` prints")
			}
		}
		for line in ExampleDocs.without_source(recorded.concat(example.bug.still_passes).append(example.bug.caught_by)) {
			$found = $found.append("`${line}` shows no source, because the build before it has no `--debug`")
		}
		for part in example.bug.named {
			if !text.contains(part) or !example.bug.replace.contains(part) {
				$found = $found.append("the comment and the recorded bug do not both say `${part}`")
			}
		}
		for part in example.bug.prints {
			if !text.contains(part) {
				$found = $found.append("the comment does not show `${part}`, which the bug prints")
			}
		}
		if example.bug.prints.is_empty() {
			$found = $found.append("nothing says what the bug prints")
		}
		$found
	}

	## The commands that profile a program whose last build has no `--debug`: the
	## report then has neither the names nor the source of Roc functions.
	without_source : List(Str) -> List(Str)
	without_source = |lines| {
		var $built = "--debug"
		var $found = []
		for line in lines {
			words = Str.split_on(line, " ")
			if Script.starts_with(line, "roc build ") {
				$built = line
			} else if Script.starts_with(line, "./") and ["suite", "profile", "bench"].contains(words.get(1) ?? "") and !$built.contains("--debug") {
				$found = $found.append(line)
			}
		}
		$found
	}

	## The most round brackets that are open at once.
	nesting : Str -> U64
	nesting = |text| {
		var $open = 0
		var $most = 0
		for byte in text.to_utf8() {
			if byte == '(' {
				$open = $open + 1
				$most = if ($open > $most) $open else $most
			} else if byte == ')' and $open > 0 {
				$open = $open - 1
			}
		}
		$most
	}

	## A command that keeps serving a report until it is stopped.
	serves : Str -> Bool
	serves = |command| Script.starts_with(command, "./") and Str.split_on(command, " ").get(1) == Ok("serve")

	## Check the served targets, since a name can also occur in a note or a command.
	report_matches : Str, Str -> Bool
	report_matches = |command, body| {
		report : { assurance : List({ name : Str, kind : Str }) }
		report = Json.parse(body) ?? return Bool.False
		has_target = |name, kind| report.assurance.contains({ name, kind })
		match Str.split_on(command, " ") {
			["./midpoint", "serve", ..] => has_target("midpoint-proof", "solve") and has_target("midpoint-check", "fuzz")
			["./main", "serve", ..] => has_target("any-split-is-fair", "fuzz")
			_ => Bool.False
		}
	}

	## The code blocks of a document that start with `open` and end with `close`.
	blocks : Str, Str, Str -> List(Str)
	blocks = |source, open, close| {
		text = Str.join_with(split_lines(source), "\n")
		Str.split_on(text, "${open}\n").drop_first(1).map(|rest| "${Str.split_on(rest, "\n${close}").first() ?? ""}\n")
	}

	## The arguments an archived case passes after the built program, for a
	## command whose output is recorded exactly.
	archived_args : Command -> Try(List(Str), [NotExact])
	archived_args = |command|
		match (command.stdout, Str.split_on(command.run, " ")) {
			(Ok(_), [program, .. as args]) if Script.starts_with(program, "./") => Ok(args)
			_ => Err(NotExact)
		}

	## The shared suite's schema accepts build modes but excludes debug symbols.
	## test-examples runs the documented commands verbatim for source profiles.
	build_args : Example -> List(Str)
	build_args = |example|
		match example.commands.keep_if(|command| Script.starts_with(command.run, "roc build ")) {
			[first, ..] => Str.split_on(first.run, " ").keep_if(|word| Script.starts_with(word, "--") and word != "--debug")
			[] => []
		}

	## Every application under examples/ has a record here and a case in
	## tests/targets.json, and nothing is recorded twice or for no application.
	complete : List(Example), List(Str), List(Str) -> Try({}, [ExampleNotInTargets(Str), ExampleNotInExamples(Str), NoSuchExample(Str)])
	complete = |examples, apps, cases| {
		for path in apps {
			if cases.keep_if(|item| item == path).len() != 1 {
				return Err(ExampleNotInTargets(path))
			}
			if examples.keep_if(|example| example.path == path).len() != 1 {
				return Err(ExampleNotInExamples(path))
			}
		}
		match examples.keep_if(|example| !apps.contains(example.path)) {
			[extra, ..] => Err(NoSuchExample(extra.path))
			[] => Ok({})
		}
	}

	## Whether a source file is an application.
	is_app : Str -> Try(Bool, _)
	is_app = |source| RocSource.app_header(source).map_ok(|headers| !headers.is_empty())
}

stated = |field| match field {
	Ok(_) => Bool.True
	Err(Missing) => Bool.False
}

split_lines : Str -> List(Str)
split_lines = |text| Str.split_on(Str.replace_each(text, "\r\n", "\n"), "\n")

drop = |text, count| Str.from_utf8_lossy(text.to_utf8().drop_first(count))

fixture_source = "app [target] { star: platform \"../platform/main.roc\" }\n\n# Try it:\n#\n#     roc build --fuzz main.roc\n#     ./main check     two rows\n#                      and more\n#\n# Write `x = 2`, and it prints\n#\n#     a finding\n#       of two\n\nimport star.Fuzz\n# ./main later\n"

fixture_example : ExampleDocs.Example
fixture_example = {
	path: "examples/x/main.roc",
	commands: [
		{ run: "roc build --fuzz main.roc", stdout: Err(Missing), prints: Err(Missing), nested: Err(Missing), attempts: Err(Missing) },
		{ run: "./main check", stdout: Ok("x: passed\n"), prints: Err(Missing), nested: Err(Missing), attempts: Err(Missing) },
	],
	bug: { file: "X.roc", find: "x = 1", replace: "x = 2", named: ["x = 2"], still_passes: [], caught_by: "./main check", exit_code: 1, prints: ["a finding of two"], attempts: Err(Missing) },
}

## The commands stop at the remark beside them, and at the first import.
expect ExampleDocs.commands(ExampleDocs.opening_comment(fixture_source)) == ["roc build --fuzz main.roc", "./main check"]

expect ["", "()()()", "a and (b or ( (c", ")((x)"].map(ExampleDocs.nesting) == [0, 1, 3, 2]

## A record that says what the comment says has no problems.
expect ExampleDocs.problems(fixture_example, fixture_source) == []

## A command added to the comment alone is reported.
expect ExampleDocs.problems(fixture_example, Str.replace_each(fixture_source, "#     ./main check", "#     ./main run\n#     ./main check")).len() == 1

## Output that the comment does not show is reported.
expect ExampleDocs.problems(fixture_example, Str.replace_each(fixture_source, "a finding", "an answer")).len() == 1

## A bug that the comment no longer names is reported.
expect ExampleDocs.problems(fixture_example, Str.replace_each(fixture_source, "x = 2", "x = 3")).len() == 1

## What is profiled is built with `--debug`.
expect ExampleDocs.without_source(["roc build --fuzz main.roc", "./main check", "./main suite --time=5", "roc build --fuzz --debug main.roc", "./main suite", "./main profile x"]) == ["./main suite --time=5"]
expect ExampleDocs.without_source(["./main suite"]) == []

## The README and the invoice example serve different reports.
served_reports = {
	midpoint = "./midpoint serve report.sqlite"
	invoice = "./main serve invoice.sqlite"
	proof = "{\"assurance\":[{\"name\":\"midpoint-proof\",\"kind\":\"solve\"},{\"name\":\"midpoint-check\",\"kind\":\"fuzz\"}]}"
	shares = "{\"assurance\":[{\"name\":\"any-split-is-fair\",\"kind\":\"fuzz\"}]}"
	ExampleDocs.serves(midpoint) and ExampleDocs.serves(invoice) and !ExampleDocs.serves("./midpoint suite --db=report.sqlite") and
		ExampleDocs.report_matches(midpoint, proof) and ExampleDocs.report_matches(invoice, shares) and
			!ExampleDocs.report_matches(midpoint, shares) and !ExampleDocs.report_matches(invoice, proof)
}

expect served_reports

## Only a command of the built program with exact output is archived.
expect fixture_example.commands.keep_oks(ExampleDocs.archived_args) == [["check"]]

expect ExampleDocs.build_args(fixture_example) == ["--fuzz"]

expect ExampleDocs.blocks("a\r\n```sh\r\none\r\ntwo\r\n```\r\nb\n```roc\nno\n```\n", "```sh", "```") == ["one\ntwo\n"]

## An application needs both records.
expect ExampleDocs.complete([fixture_example], ["examples/x/main.roc"], ["examples/x/main.roc"]) == Ok({})
expect ExampleDocs.complete([fixture_example], ["examples/x/main.roc"], []) == Err(ExampleNotInTargets("examples/x/main.roc"))
expect ExampleDocs.complete([], ["examples/x/main.roc"], ["examples/x/main.roc"]) == Err(ExampleNotInExamples("examples/x/main.roc"))
expect ExampleDocs.complete([fixture_example], [], []) == Err(NoSuchExample("examples/x/main.roc"))
