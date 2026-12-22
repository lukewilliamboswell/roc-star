import cli.Path
import Files

## Compares what a user can rely on with the promises that are checked.
##
## It lists the commands, options, metrics, exit statuses, verdict and status
## words, target kinds and the platform functions that make a target, each from
## the place that decides about it. tests/behaviours.json must name every one,
## and a promise without a row must name a test that exists.
##
## An option is a string in the host's source that reads `--name`, `--name=` or
## `--name=value`, outside a `test`. The parsers compare with such strings, so
## an option cannot exist without one, and moving or renaming a function
## changes nothing. A place that is not found is an error, never an empty list.
##
## This reads the source and compiles nothing, so it runs wherever Roc does.
##
## What has no such place is left to review: the text of messages, the shape of
## the report files, and the words of `Model` and `Solve`.
Promises := [].{

	## The text of a file, by its path from the root of the repository.
	Source : { path : Str, text : Str }

	Reference : { file : Try(Str, [Missing]), name : Try(Str, [Missing]), row : Try(Str, [Missing]) }

	Table : {
		rows : List({ id : Str, run : List(Str), exit : I64, names : Try(List(Str), [Missing]), known_defect : Try({ issue : Try(U64, [Missing]) }, [Missing]) }),
		without_row : List({ id : Str, names : Try(List(Str), [Missing]), tests : Try(List(Reference), [Missing]), untested : Try(Str, [Missing]) }),
	}

	## The inventory, what is wrong, and how many promises have no test.
	check! : Path => Try({ inventory : List(Str), problems : List(Str), untested : U64 }, _)
	check! = |root| {
		read! = |path| Ok({ path, text: Path.read_utf8!(Path.join(root, path))? })
		var $host = []
		for folder in ["src", "src/perf"] {
			for path in Files.direct_files!(Path.join(root, folder))? {
				name = Path.filename(path).map_ok(Path.display) ?? ""
				if name.ends_with(".zig") {
					$host = $host.append(read!("${folder}/${name}")?)
				}
			}
		}
		var $modules = []
		for part in exposed {
			$modules = $modules.append({ path: part, text: read!("platform/${part}.roc")?.text })
		}
		found = Promises.inventory($host, $modules)?
		table = Promises.parse(read!("tests/behaviours.json")?.text)?
		var $tests = []
		for file in table.without_row.fold([], |all, entry| all.concat((entry.tests ?? []).keep_oks(|one| one.file))) {
			if !$tests.any(|one| one.path == file) and Path.exists!(Path.join(root, file))? {
				$tests = $tests.append(read!(file)?)
			}
		}
		compared = Promises.compare(found.items, table, $tests)
		Ok({ inventory: found.items, problems: found.problems.concat(compared.problems), untested: compared.untested })
	}

	parse : Str -> Try(Table, _)
	parse = |text| {
		table : Table
		table = Json.parse(text).map_err(|err| InvalidBehaviours(err))?
		Ok(table)
	}

	## What a user can rely on, as tests/behaviours.json names it.
	inventory : List(Source), List(Source) -> Try({ items : List(Str), problems : List(Str) }, _)
	inventory = |host, modules| {
		text_of = |path| host.find_first(|one| one.path == path).map_ok(|one| one.text).map_err(|_| NoSource(path))
		suite = text_of("src/suite_command.zig")?
		verdict = text_of("src/verdict.zig")?
		search = text_of("src/perf/search.zig")?
		commands = Promises.strings(Promises.block(text_of("src/commands.zig")?, "pub const target_commands = ")?)
		written = unique(host.fold([], |all, one| all.concat(Promises.options(one.text))))
		stale = not_offered.keep_if(|name| !written.contains(name))
		metrics = Promises.strings(Promises.block(search, "pub fn metricFlag(")?)
		if metrics.len() != Promises.tags(search, "Metric")?.len() {
			return Err(NotUnderstood("the names of the metrics in src/perf/search.zig"))
		}
		statuses = Promises.arms(Promises.block(suite, "    pub fn exitCode(")?).map_try(|value| if (value == "nothing_exit") Promises.constant(verdict, value) else Ok(value))?
		exits = statuses.concat([
			Promises.constant(text_of("src/quality_runner.zig")?, "interrupted_exit")?,
			Promises.constant(text_of("src/exit_cause.zig")?, "engine_failure")?,
		])
		if commands.is_empty() or statuses.is_empty() {
			return Err(NotUnderstood("the commands or the exit statuses"))
		}
		words = |kind, text, name| Ok(Promises.tags(text, name)?.map(|tag| "${kind}:${tag}"))
		makers = modules.fold(
			[],
			|all, part| all.concat(
				Promises.declared(part.text)
					.keep_if(|one| before(one.type, " where ").ends_with("-> Target"))
					.map(|one| "${part.path}.${one.name}"),
			),
		)
		kinds = modules.keep_if(|part| part.path == "Target").fold([], |all, part| all.concat(Promises.declared(part.text).keep_if(|one| one.name == "Kind")))
		target_kinds = match kinds {
			[kind] => pieces(kind.type, [91, 93, 44, 32, 9])
			_ => return Err(NotUnderstood("`Kind` in platform/Target.roc"))
		}
		Ok({
			items: unique(
				commands.map(|name| "command:${name}")
					.concat(written.keep_if(|name| !not_offered.contains(name)))
					.concat(metrics.map(|name| "metric:${name}"))
					.concat(exits.map(|code| "exit:${code}"))
					.concat(words("verdict", verdict, "Verdict")?)
					.concat(words("status", suite, "Status")?)
					.concat(words("stopped by", suite, "StopCause")?)
					.concat(words("mutant", suite, "MutationOutcome")?)
					.concat(words("suite kind", suite, "Kind")?)
					.concat(makers)
					.concat(target_kinds.map(|tag| "target kind:${tag}")),
			),
			problems: stale.map(|name| "${name}: scripts/src/Promises.roc says that it is not offered, and no source has it any more; remove it there"),
		})
	}

	## Every string that reads like an option, in Zig source outside a `test`.
	## `--max-` begins a limit on a metric, which has a name of its own here.
	options : Str -> List(Str)
	options = |source| {
		var $in_test = False
		var $found = []
		for line in lines(source) {
			# `zig fmt` ends a test at the first brace without an indent.
			if line.starts_with("test \"") or line.starts_with("test {") {
				$in_test = !line.ends_with("}")
			} else if $in_test {
				$in_test = line != "}"
			} else if line.contains("\"--") {
				for text in Promises.strings([line]) {
					match option_name(text) {
						Ok(name) => {
							$found = $found.append(if (name == "--max-") "--max-METRIC" else name)
						}
						Err(NoOption) => {}
					}
				}
			}
		}
		$found
	}

	## The strings in lines of Zig, as they are written there. None goes over
	## a line. `\\` starts a line of text, which is no string that is compared.
	strings : List(Str) -> List(Str)
	strings = |zig| zig.fold(
		[],
		|all, line| {
			var $found = all
			var $text = []
			var $at = Code
			for byte in line.to_utf8() {
				match $at {
					Code => {
						$at = match byte {
							34 => Text
							39 => Character
							47 => Slash
							92 => End
							_ => Code
						}
					}
					Slash => {
						$at = match byte {
							47 => End
							34 => Text
							39 => Character
							_ => Code
						}
					}
					Text => {
						if byte == 34 {
							$found = $found.append(Str.from_utf8_lossy($text))
							$text = []
							$at = Code
						} else {
							$text = $text.append(byte)
							$at = if (byte == 92) TextEscape else Text
						}
					}
					TextEscape => {
						$text = $text.append(byte)
						$at = Text
					}
					Character => {
						$at = match byte {
							39 => Code
							92 => CharacterEscape
							_ => Character
						}
					}
					CharacterEscape => {
						$at = Character
					}
					End => {}
				}
			}
			$found
		},
	)

	## The lines of the declaration that starts with `start`, up to the brace
	## that closes it, which `zig fmt` gives the same indent.
	block : Str, Str -> Try(List(Str), [NotUnderstood(Str)])
	block = |source, start| {
		indent = Str.repeat(" ", start.to_utf8().len() - start.trim_start().to_utf8().len())
		var $found = []
		for line in lines(source) {
			if $found.is_empty() {
				if line.starts_with(start) {
					if line.ends_with("};") {
						return Ok([line])
					}
					$found = [line]
				}
			} else if line == "${indent}}" or line == "${indent}};" {
				return Ok($found)
			} else {
				$found = $found.append(line)
			}
		}
		Err(NotUnderstood("`${start}`"))
	}

	## The names of a Zig `enum`, which come before its functions.
	tags : Str, Str -> Try(List(Str), [NotUnderstood(Str)])
	tags = |source, name| {
		all = Promises.block(source, "pub const ${name} = enum")?
		one_line = match all {
			[only] => pieces(before(after(only, "{"), "}"), [44])
			_ => {
				var $names = []
				for line in all.drop_first(1) {
					text = line.trim()
					if text.starts_with("pub ") or text.starts_with("fn ") or text.starts_with("const ") {
						break
					}
					if !text.is_empty() and !text.starts_with("//") {
						$names = $names.concat(pieces(before(text, "//"), [44]))
					}
				}
				$names
			}
		}
		found = one_line.map(|tag| before(tag, "=").trim().replace_each("@\"", "").replace_each("\"", "")).keep_if(|tag| !tag.is_empty())
		if (found.is_empty() or found.any(|tag| tag.contains(" "))) Err(NotUnderstood("the names of `${name}`")) else Ok(found)
	}

	## What the arms of a `switch` give.
	arms : List(Str) -> List(Str)
	arms = |zig| zig.keep_if(|line| line.contains("=> ")).map(|line| after(line, "=> ").replace_each(",", "").trim())

	constant : Str, Str -> Try(Str, [NotUnderstood(Str)])
	constant = |source, name| {
		found = lines(source).keep_if(|line| line.starts_with("pub const ${name} =") or line.starts_with("pub const ${name}:"))
		value = found.map(|line| after(line, "= ").replace_each(";", "").trim())
		match value {
			[number] if !number.is_empty() and number.to_utf8().all(is_digit) => Ok(number)
			_ => Err(NotUnderstood("`${name}`"))
		}
	}

	## The annotations of a module's own names. `roc fmt`, which the checks
	## require, puts each at one tab, before the line that defines the name.
	declared : Str -> List({ name : Str, type : Str })
	declared = |source| {
		var $found = []
		var $open = Err(Closed)
		for line in lines(source) {
			more = match line.to_utf8() {
				# A type that goes on over more lines has them further in, or
				# closes a bracket.
				[9, second, ..] => [9, 125, 93, 41, 45].contains(second)
				_ => False
			}
			match $open {
				Ok(one) if more => {
					$open = Ok({ name: one.name, type: "${one.type} ${line.trim()}" })
				}
				_ => {
					match $open {
						Ok(one) => {
							$found = $found.append(one)
						}
						Err(Closed) => {}
					}
					$open = annotation(line)
				}
			}
		}
		match $open {
			Ok(one) => $found.append(one)
			Err(Closed) => $found
		}
	}

	## What the table does not name, and what it names wrongly.
	compare : List(Str), Table, List(Source) -> { problems : List(Str), untested : U64 }
	compare = |items, table, sources| {
		metrics = items.keep_if(|item| item.starts_with("metric:")).map(|item| after(item, "metric:"))
		var $named = []
		var $problems = []
		for row in table.rows {
			var $command = Err(Missing)
			for argument in row.run {
				match option_name(before(argument, "=")) {
					Ok(option) => {
						$named = $named.append(option)
						metric = before(after(option, "--max-"), "-per-byte")
						if option.starts_with("--max-") and metrics.contains(metric) {
							$named = $named.concat(["--max-METRIC", "metric:${metric}"])
						}
					}
					Err(NoOption) => {
						if $command == Err(Missing) {
							$command = Ok(argument)
							$named = $named.append("command:${argument}")
						}
					}
				}
			}
			$named = $named.append("exit:${row.exit.to_str()}").concat(row.names ?? [])
			$problems = $problems.concat(wrong_names(items, row.id, row.names ?? []))
			match row.known_defect {
				Ok({ issue: Err(Missing) }) => {
					$problems = $problems.append("${row.id}: a known defect needs the number of its issue, `\"issue\": N`")
				}
				_ => {}
			}
		}
		var $untested = 0
		for entry in table.without_row {
			$named = $named.concat(entry.names ?? [])
			$problems = $problems.concat(wrong_names(items, entry.id, entry.names ?? []))
			tests = entry.tests ?? []
			match entry.untested {
				Ok(reason) => {
					$untested = $untested + 1
					if reason.trim().is_empty() {
						$problems = $problems.append("${entry.id}: `untested` gives no reason")
					}
				}
				Err(Missing) => {}
			}
			if tests.is_empty() == (entry.untested == Err(Missing)) {
				$problems = $problems.append("${entry.id}: a promise without a row has either `tests`, a list of {\"file\", \"name\"}, or `untested`, the reason why nothing tests it")
			}
			for one in tests {
				match reference_problem(table, sources, one) {
					Ok(problem) => {
						$problems = $problems.append("${entry.id}: ${problem}")
					}
					Err(Exists) => {}
				}
			}
		}
		named = $named
		missing = items.keep_if(|item| !named.contains(item)).map(
			|item| {
				row = if (["--", "command:", "exit:"].any(|start| item.starts_with(start))) "uses it" else "has it in `names`"
				"${item}: a user can rely on this, and no promise names it. Add a row to tests/behaviours.json that ${row}, or an entry to its `without_row` with it in `names` and the test in `tests`"
			},
		)
		{ problems: $problems.concat(missing), untested: $untested }
	}

	## Whether Zig source has a test of this name.
	has_test : Str, Str -> Bool
	has_test = |source, name| lines(source).any(|line| line.starts_with("test \"${name}\" {"))
}

## Strings that read like options and are none of ours for a user: the host
## passes them to its own processes, or to another program.
not_offered = [
	# To a worker, a crash probe or a recording's own checks.
	"--artifact-dir",
	"--drift-sentinel",
	"--goal-dir",
	"--health",
	"--mutant",
	"--print-final-stats",
	"--probe-frame",
	"--probe-inputs-only",
	"--probe-status",
	"--profile-time",
	"--progress-fd",
	"--suite-shrink",
	"--time-limit",
	# To `roc`, `git` or a package tool.
	"--debug",
	"--fuzz",
	"--porcelain",
	"--quiet",
	"--short",
	"--untracked-files",
]

exposed = ["Arbitrary", "Bench", "Fuzz", "Health", "Model", "Solve", "Star", "Target"]

lines : Str -> List(Str)
lines = |text| text.split_on("\n").map(|line| if (line.ends_with("\r")) before(line, "\r") else line)

before : Str, Str -> Str
before = |text, mark| match text.split_first(mark) {
	Ok(split) => split.before
	Err(_) => text
}

after : Str, Str -> Str
after = |text, mark| match text.split_first(mark) {
	Ok(split) => split.after
	Err(_) => text
}

## The parts between any of these bytes, without the empty ones.
pieces : Str, List(U8) -> List(Str)
pieces = |text, marks| {
	last = text.to_utf8().fold(
		{ done: [], part: [] },
		|state, byte| if (marks.contains(byte)) { done: state.done.append(state.part), part: [] } else { ..state, part: state.part.append(byte) },
	)
	last.done.append(last.part).map(|part| Str.from_utf8_lossy(part).trim()).keep_if(|part| !part.is_empty())
}

unique : List(Str) -> List(Str)
unique = |items| items.fold([], |found, item| if (found.contains(item)) found else found.append(item))

is_digit : U8 -> Bool
is_digit = |byte| byte >= '0' and byte <= '9'

is_lower : U8 -> Bool
is_lower = |byte| byte >= 'a' and byte <= 'z'

option_name : Str -> Try(Str, [NoOption])
option_name = |text| {
	name = before(text, "=")
	match name.to_utf8() {
		['-', '-', first, .. as rest] if is_lower(first) and rest.all(|byte| is_lower(byte) or is_digit(byte) or byte == '-') and !text.contains(" ") and !text.contains("\\") => Ok(name)
		_ => Err(NoOption)
	}
}

annotation : Str -> Try({ name : Str, type : Str }, [Closed])
annotation = |line| match line.to_utf8() {
	['\t', second, ..] if second != '\t' and second != '#' => match line.split_first(" :") {
		Ok(split) => {
			name = split.before.trim()
			if (name.is_empty() or [" ", "=", "{", "(", "\""].any(|mark| name.contains(mark))) Err(Closed) else Ok({ name, type: split.after.trim() })
		}
		Err(_) => Err(Closed)
	}
	_ => Err(Closed)
}

wrong_names : List(Str), Str, List(Str) -> List(Str)
wrong_names = |items, id, names| names.keep_if(|name| !items.contains(name)).map(|name| "${id}: `names` has ${name}, which is nothing a user can rely on now; correct or remove it")

## A test that a promise names must exist: `{"row": ID}` in the same table, or
## `{"file": PATH, "name": NAME}`. The name is a `test` in Zig, or a step that a
## Zig program without tests names in quotes, and a definition in Roc. The
## `expect`s of Roc have no name, so a file of them stands alone.
reference_problem : Promises.Table, List(Promises.Source), Promises.Reference -> Try(Str, [Exists])
reference_problem = |table, sources, one| match (one.row, one.file) {
	(Ok(wanted), _) => if (table.rows.any(|row| row.id == wanted)) Err(Exists) else Ok("there is no row ${wanted}")
	(Err(Missing), Err(Missing)) => Ok("an entry of `tests` needs a `file` or a `row`")
	(Err(Missing), Ok(path)) => match sources.find_first(|source| source.path == path) {
		Err(_) => Ok("there is no file ${path}")
		Ok({ path: _, text }) => {
			is_zig = path.ends_with(".zig")
			with_tests = is_zig and lines(text).any(|line| line.starts_with("test \""))
			match one.name {
				Err(Missing) => if (with_tests) Ok("${path} has tests with names; say which") else Err(Exists)
				Ok(name) => {
					found = if with_tests {
						Promises.has_test(text, name)
					} else if is_zig {
						text.contains("\"${name}\"")
					} else {
						lines(text).any(|line| line.trim().starts_with("${name} ="))
					}
					if (found) Err(Exists) else Ok("${path} has no test `${name}`")
				}
			}
		}
	}
}

# An option is a whole string outside a test, and a function's name is nothing.
expect {
	source = Str.join_with(
		[
			"// \"--in-a-comment\"",
			"fn renamed(arg: []const u8) bool {",
			"    if (startsWith(arg, \"--max-\") or startsWith(arg, \"--time=\")) return true; // \"--behind-code\"",
			"    print(\"--in-a-message needs a value\", .{});",
			"    if (c == '\"' or c == '\\'') return eql(arg, \"--quoted\");",
			"    const text =",
			"        \\\\ \"--in-long-text\"",
			"    ;",
			"    return eql(arg, \"--timer=ticker\") or eql(arg, \"--\") or eql(arg, \"-v\") or eql(arg, \"\\\"--escaped\");",
			"}",
			"test \"x\" {",
			"    if (true) { _ = \"--in-a-test\"; }",
			"}",
			"const last = \"--last\";\r",
		],
		"\n",
	)
	Promises.options(source) == ["--max-METRIC", "--time", "--quoted", "--timer", "--last"]
}

# The names of an enumeration, in either form of `zig fmt`, without its functions.
expect Promises.tags("pub const Verdict = enum { passed, @\"error\" };\n", "Verdict") == Ok(["passed", "error"])

expect {
	source = "pub const Status = enum(u8) {\n    good,\n    /// Says, a lot.\n    bad = 3, // for now\n\n    pub fn exitCode(status: Status) u8 {\n        return switch (status) {\n            .good => 0,\n            .bad => 1,\n        };\n    }\n};\n"
	Promises.tags(source, "Status") == Ok(["good", "bad"]) and Promises.block(source, "    pub fn exitCode(").map_ok(Promises.arms) == Ok(["0", "1"])
}

# A place that moved is an error, not an empty list.
expect Promises.tags("pub const Verdicts = enum { passed };\n", "Verdict") == Err(NotUnderstood("`pub const Verdict = enum`"))
expect Promises.tags("pub const Verdict = enum {};\n", "Verdict") == Err(NotUnderstood("the names of `Verdict`"))
expect Promises.constant("pub const stop: u8 = 130;\n", "stop") == Ok("130")
expect Promises.constant("pub const stop = other;\n", "stop") == Err(NotUnderstood("`stop`"))

# A type on more than one line is read whole, and only a module's own names count.
expect Promises.declared("\tone : Spec -> Target\n\tone = |spec| {\n\t\tinner : U8 -> Target\n\t}\n\ttwo! : {\n\t\tname : Str,\n\t} -> Target\n\t## three : Target\n\tkinds : [A, B]\r\n") == [
	{ name: "one", type: "Spec -> Target" },
	{ name: "two!", type: "{ name : Str, } -> Target" },
	{ name: "kinds", type: "[A, B]" },
]

# What no promise names, and what a promise names wrongly, is said.
expect {
	items = ["command:cost", "--max-METRIC", "metric:allocs", "exit:1", "--new", "target kind:New"]
	table = Promises.parse(
		\\{"rows": [{"id": "A", "run": ["--target=x", "cost", "--max-allocs-per-byte=1"], "exit": 1, "known_defect": {"waits_for": "a fix"}}],
		\\ "without_row": [
		\\  {"id": "B", "names": ["--gone"], "tests": [{"row": "A"}, {"row": "Z"}, {"file": "src/none.zig"}]},
		\\  {"id": "C", "untested": "only noise shows it"},
		\\  {"id": "D"},
		\\  {"id": "E", "untested": " "}]}
	)
	starts = [
		"A: a known defect needs",
		"B: `names` has --gone",
		"B: there is no row Z",
		"B: there is no file src/none.zig",
		"D: a promise without a row has either",
		"E: `untested` gives no reason",
		"--new: a user can rely on this",
		"target kind:New: a user can rely on this",
	]
	match table {
		Ok(read) => {
			compared = Promises.compare(items, read, [])
			compared.untested == 2 and compared.problems.len() == starts.len() and starts.all(|start| compared.problems.any(|problem| problem.starts_with(start)))
		}
		Err(_) => False
	}
}

# A named test must be there under that name.
expect {
	table = { rows: [], without_row: [] }
	sources = [
		{ path: "a.zig", text: "test \"it holds twice\" {\n// test \"it holds\" {\n" },
		{ path: "b.zig", text: "step(\"it holds\");\n" },
		{ path: "c.roc", text: "\tstep_two! = |x| step!(x)\n" },
	]
	problem = |file, name| reference_problem(table, sources, { file: Ok(file), name: Ok(name), row: Err(Missing) })
	problem("a.zig", "it holds twice") == Err(Exists)
		and problem("a.zig", "it holds") == Ok("a.zig has no test `it holds`")
		and problem("b.zig", "it holds") == Err(Exists)
		and problem("c.roc", "step_two!") == Err(Exists)
		and problem("c.roc", "step!") == Ok("c.roc has no test `step!`")
}
