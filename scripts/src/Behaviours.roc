import cli.Path
import Project
import "../../tests/behaviours.json" as written : Str

## The promises of tests/behaviours.json, each with the command that shows it.
Behaviours := [].{

	## One thing to do before the command. Each step sets one of `write`,
	## `copy`, `edit`, `sql` or `run`; the other fields belong to it.
	Step : {
		write : Try(Str, [Missing]),
		text : Try(Str, [Missing]),
		times : Try(U64, [Missing]),
		copy : Try(Str, [Missing]),
		to : Try(Str, [Missing]),
		edit : Try(Str, [Missing]),
		after : Try(Str, [Missing]),
		number : Try(Str, [Missing]),
		sql : Try(Str, [Missing]),
		file : Try(Str, [Missing]),
		script : Try(Str, [Missing]),
		run : Try(List(Str), [Missing]),
		exit : Try(I32, [Missing]),
	}

	## What a file must be afterwards.
	FileFact : {
		file : Str,
		text : Try(Str, [Missing]),
		same_as : Try(Str, [Missing]),
		contains : Try(Str, [Missing]),
		at_least : Try(U64, [Missing]),
		at_most : Try(U64, [Missing]),
	}

	## The first column of a query on a recording, a text for each row.
	RecordedFact : { db : Str, query : Str, is : List(Str) }

	## `host` is another name than the server's own in the `Host` header.
	Request : { path : Str, token : Str, host : Try(Str, [Missing]), status : U16 }

	Row : {
		id : Str,
		case : Try(Str, [Missing]),
		twin : Try(Str, [Missing]),
		promise : Str,
		why : Str,
		verdict : Str,
		program : Str,
		budget_ms : U64,
		slow_because : Try(Str, [Missing]),
		setup : Try(List(Step), [Missing]),
		run : List(Str),
		event : Try({ after : Str, do : Str }, [Missing]),
		exit : I32,
		prints : Try(List(Str), [Missing]),
		not_prints : Try(List(Str), [Missing]),
		state : Try(List(RecordedFact), [Missing]),
		files : Try(List(FileFact), [Missing]),
		requests : Try(List(Request), [Missing]),
		not_on : Try({ windows : Try(Str, [Missing]), linux : Try(Str, [Missing]), macos : Try(Str, [Missing]) }, [Missing]),
		known_defect : Try({ issue : U64, waits_for : Str, shows : Str }, [Missing]),
	}

	Program : { name : Str, source : Str, options : List(Str), budget_ms : U64 }

	Table : { schema : U64, budget_ms : U64, programs : List(Program), rows : List(Row), without_row : List({ id : Str, promise : Str, because : Str, untested : Try(Str, [Missing]) }) }

	load! : Path => Try(Table, _)
	load! = |root| {
		Behaviours.parse(Path.read_utf8!(Path.join(root, "tests/behaviours.json"))?)
	}

	parse : Str -> Try(Table, _)
	parse = |text| {
		table : Table
		table = Json.parse(text).map_err(|err| InvalidBehaviours(err))?
		if (table.schema == 1) Ok(table) else Err(InvalidBehaviours(UnknownSchema))
	}

	name : Row -> Str
	name = |row| match row.case {
		Ok(case) => "${row.id} ${case}"
		Err(Missing) => row.id
	}

	select : List(Row), List(Str) -> Try(List(Row), [NoSuchBehaviour(List(Str))])
	select = |rows, selected| {
		missing = selected.keep_if(|selector| !rows.any(|row| selector == row.id or selector == Behaviours.name(row)))
		if !missing.is_empty() {
			return Err(NoSuchBehaviour(missing))
		}
		chosen = rows.keep_if(|row| selected.is_empty() or selected.contains(row.id) or selected.contains(Behaviours.name(row)))
		if (chosen.is_empty()) Err(NoSuchBehaviour(selected)) else Ok(chosen)
	}

	## A known defect must show itself in the way that its mark describes, so that
	## another failure does not hide behind it.
	assess : Row, List(Str) -> [Holds, Known(Str), Wrong(List(Str))]
	assess = |row, mismatches|
		match row.known_defect {
			Ok({ waits_for, shows, .. }) =>
				if mismatches.is_empty() {
					Wrong(["this holds now: remove `known_defect` (${waits_for}) from the row"])
				} else if !shows.trim().is_empty() and mismatches.all(|line| line.contains(shows)) {
					Known(waits_for)
				} else {
					Wrong(mismatches.append("only mismatches containing `${shows}` count as the known defect"))
				}
			Err(Missing) => if (mismatches.is_empty()) Holds else Wrong(mismatches)
		}

	verdicts = ["passes", "fails", "not judged", "refuses", "does"]

	## Whether `other` fails under a check that always gives `verdict`. A
	## failure needs a pass beside it; a pass or an open question needs either.
	opposite : Str, Str -> Bool
	opposite = |verdict, other| match verdict {
		"passes" => other == "fails" or other == "not judged"
		"fails" => other == "passes"
		_ => other == "passes" or other == "fails"
	}

	## Whether another program beside it could change what the row shows: it
	## measures time or memory, or something happens to it at a moment.
	runs_alone : Row -> Bool
	runs_alone = |row| {
		setups = (row.setup ?? []).map(|step| step.run ?? [])
		limits = ["--time", "--timeout", "--query-timeout", "--memory-limit", "--max-ns", "--max-growth=ns", "--crash-probe-timeout"]
		measures = |kind| kind == "bench" or kind == "profile"
		needs_isolation = |word| match word.split_first("=") {
			Ok({ before: "--only", after }) => after.split_on(",").any(measures)
			_ => measures(word) or limits.any(|limit| word.starts_with(limit))
		}
		row.event != Err(Missing) or [row.run].concat(setups).any(|run| run.any(needs_isolation))
	}

	## Decide which rows can run together before building their programs.
	plan : List(Row), Project.Target -> { together : List(Row), alone : List(Row), skipped : List(Str) }
	plan = |rows, host| {
		var $together = []
		var $alone = []
		var $skipped = []
		for row in rows {
			reason = match row.not_on {
				Ok({ windows, linux, macos }) => match host {
					X64Mingw => windows
					Arm64Mac => macos
					X64Musl => linux
				}
				Err(Missing) => Err(Missing)
			}
			match reason {
				Ok(why) => {
					$skipped = $skipped.append("${Behaviours.name(row)}: ${why}")
				}
				Err(Missing) if Behaviours.runs_alone(row) => {
					$alone = $alone.append(row)
				}
				Err(Missing) => {
					$together = $together.append(row)
				}
			}
		}
		{ together: $together, alone: $alone, skipped: $skipped }
	}

	## Share the rows among `workers`, each to the one with the least to do so
	## far, the longest rows first.
	shares : List(Row), U64 -> List(List(Str))
	shares = |rows, workers| {
		longest_first = rows.sort_with(|a, b| if (a.budget_ms > b.budget_ms) Before else if (a.budget_ms < b.budget_ms) After else Same)
		var $shares = List.repeat({ names: [], total: 0 }, U64.min(rows.len(), U64.max(workers, 1)))
		for row in longest_first {
			least = $shares.fold(U64.highest, |found, share| U64.min(found, share.total))
			at = $shares.find_first_index(|share| share.total == least) ?? 0
			$shares = $shares.map_with_index(|share, index| if (index == at) { names: share.names.append(Behaviours.name(row)), total: share.total + row.budget_ms } else share)
		}
		$shares.map(|share| share.names).keep_if(|names| !names.is_empty())
	}

	## A row that no option can make shorter says why, and is still bounded.
	budget_problem : Row -> Try(Str, [Fits])
	budget_problem = |row| match row.slow_because {
		_ if row.budget_ms == 0 => Ok("a row needs a budget")
		_ if row.budget_ms > 15_000 => Ok("a row takes at most 15 seconds, whatever the reason")
		Err(Missing) if row.budget_ms > 10_000 => Ok("a row over 10 seconds needs `slow_because`")
		Ok(why) if row.budget_ms > 10_000 and why.trim().is_empty() => Ok("`slow_because` gives no reason")
		Ok(_) if row.budget_ms <= 10_000 => Ok("`slow_because` is only for a row over 10 seconds")
		_ => Err(Fits)
	}

	## What is wrong with the table itself. A verdict needs its opposite beside
	## it, or a program that always gives that verdict would hold: another case
	## of the same id, or the row that `twin` names.
	problems : Table -> List(Str)
	problems = |table| {
		names = table.rows.map(Behaviours.name)
		var $found = []
		for row in table.rows {
			this = Behaviours.name(row)
			if names.count_if(|other| other == this) != 1 {
				$found = $found.append("${this}: two rows have this name")
			}
			if !verdicts.contains(row.verdict) {
				$found = $found.append("${this}: unknown verdict ${row.verdict}")
			}
			match Behaviours.budget_problem(row) {
				Ok(problem) => {
					$found = $found.append("${this}: ${problem}")
				}
				Err(Fits) => {}
			}
			if row.verdict == "refuses" and row.exit == 0 {
				$found = $found.append("${this}: a command that refuses does not exit with 0")
			}
			if !table.programs.any(|program| program.name == row.program) {
				$found = $found.append("${this}: no program is called ${row.program}")
			}
			is_twin = |other| match row.twin {
				Ok(named) => Behaviours.name(other) == named
				Err(Missing) => other.id == row.id
			}
			if ["passes", "fails", "not judged"].contains(row.verdict) and !table.rows.any(|other| is_twin(other) and Behaviours.opposite(row.verdict, other.verdict)) {
				$found = $found.append("${this}: no twin has the opposite verdict")
			}
		}
		$found
	}
}

a_row : Str, Str, Str -> Behaviours.Row
a_row = |id, case, verdict| {
	id,
	case: Ok(case),
	twin: Err(Missing),
	promise: "",
	why: "",
	verdict,
	program: "battery",
	budget_ms: 1000,
	slow_because: Err(Missing),
	setup: Err(Missing),
	run: [],
	event: Err(Missing),
	exit: 0,
	prints: Err(Missing),
	not_prints: Err(Missing),
	state: Err(Missing),
	files: Err(Missing),
	requests: Err(Missing),
	not_on: Err(Missing),
	known_defect: Err(Missing),
}

problems_of : List(Behaviours.Row) -> List(Str)
problems_of = |rows| Behaviours.problems({
	schema: 1,
	budget_ms: 5000,
	programs: [{ name: "battery", source: "", options: [], budget_ms: 3000 }],
	rows,
	without_row: [],
})

passes = a_row("A-01", "good", "passes")

selection_checks = {
	rows = [passes, a_row("A-01", "bad", "fails")]
	Behaviours.select(rows, ["A-01", "B-01"]) == Err(NoSuchBehaviour(["B-01"]))
		and Behaviours.select(rows, ["A-01 good", "A-01"]) == Ok(rows)
		and Behaviours.select(rows, ["A-01 bad"]) == Ok(rows.drop_first(1))
		and Behaviours.select(rows, []) == Ok(rows)
		and Behaviours.runs_alone({ ..passes, run: ["suite", "--only=fuzz,profile"] })
		and Behaviours.runs_alone({ ..passes, run: ["suite", "--only=bench,model"] })
		and !Behaviours.runs_alone({ ..passes, run: ["suite", "--only=solve,model"] })
}

expect selection_checks

expect {
	skip = { ..passes, case: Ok("skip"), not_on: Ok({ windows: Err(Missing), linux: Ok("reason"), macos: Err(Missing) }) }
	bench = { ..passes, case: Ok("timed"), run: ["bench"] }
	Behaviours.plan([skip, bench, passes], Project.Target.(X64Musl)) == { together: [passes], alone: [bench], skipped: ["A-01 skip: reason"] }
		and Behaviours.plan([skip], Project.Target.(X64Mingw)).together == [skip]
}

defect_checks = {
	row = { ..passes, known_defect: Ok({ issue: 1, waits_for: "the fix", shows: "missing" }) }
	Behaviours.assess(row, ["out is missing"]) == Known("the fix")
		and Behaviours.assess(row, ["out is missing", "ended with Exited(2)"]) != Known("the fix")
		and Behaviours.assess(row, []) == Wrong(["this holds now: remove `known_defect` (the fix) from the row"])
		and Behaviours.assess({ ..row, known_defect: Ok({ issue: 1, waits_for: "the fix", shows: "" }) }, ["failed"]) != Known("the fix")
		and Behaviours.assess(row, ["ended with Exited(2)"]) != Known("the fix")
}

expect defect_checks

expect problems_of([passes, a_row("A-01", "bad", "fails")]) == []

# A verdict alone, or beside the same verdict, proves nothing.
expect problems_of([passes]) == ["A-01 good: no twin has the opposite verdict"]

expect problems_of([a_row("A-01", "bad", "fails"), a_row("A-01", "open", "not judged")]) == ["A-01 bad: no twin has the opposite verdict"]

# A twin of another promise counts only when it is named.
expect problems_of([a_row("A-02", "bad", "fails"), passes, a_row("A-01", "bad", "fails")]) == ["A-02 bad: no twin has the opposite verdict"]

expect problems_of([{ ..a_row("A-02", "bad", "fails"), twin: Ok("A-01 good") }, { ..passes, twin: Ok("A-02 bad") }]) == []

expect problems_of([a_row("A-01", "", "does"), a_row("A-01", "", "does")]) == ["A-01 : two rows have this name", "A-01 : two rows have this name"]

expect problems_of([{ ..a_row("A-01", "slow", "does"), program: "none", budget_ms: 11_000 }]) == ["A-01 slow: a row over 10 seconds needs `slow_because`", "A-01 slow: no program is called none"]

expect problems_of([a_row("A-01", "odd", "maybe")]) == ["A-01 odd: unknown verdict maybe"]

# Without this a refusal that reads as a pass would need no twin.
expect problems_of([a_row("A-01", "asked", "refuses")]) == ["A-01 asked: a command that refuses does not exit with 0"]

expect problems_of([{ ..a_row("A-01", "asked", "refuses"), exit: 2 }]) == []

budget_problem_of : U64, Try(Str, [Missing]) -> Try(Str, [Fits])
budget_problem_of = |budget_ms, slow_because| Behaviours.budget_problem({ ..passes, budget_ms, slow_because })

expect budget_problem_of(10_000, Err(Missing)) == Err(Fits)

expect budget_problem_of(10_001, Err(Missing)) == Ok("a row over 10 seconds needs `slow_because`")

expect budget_problem_of(15_000, Ok("no option ends it sooner")) == Err(Fits)

expect budget_problem_of(15_001, Ok("no option ends it sooner")) == Ok("a row takes at most 15 seconds, whatever the reason")

expect budget_problem_of(11_000, Ok(" ")) == Ok("`slow_because` gives no reason")

expect budget_problem_of(1000, Ok("no option ends it sooner")) == Ok("`slow_because` is only for a row over 10 seconds")

expect Behaviours.shares([a_row("A", "1", "does"), { ..a_row("A", "2", "does"), budget_ms: 2500 }, a_row("A", "3", "does"), a_row("A", "4", "does")], 2) == [["A 2"], ["A 1", "A 3", "A 4"]]

expect Behaviours.shares([passes], 2) == [["A-01 good"]]

expect [["bench"], ["run", "--time=5"], ["suite", "--timeout=2"], ["cost", "in", "--max-ns=1"]].all(|run| Behaviours.runs_alone({ ..passes, run }))

expect !Behaviours.runs_alone({ ..passes, run: ["run", "--runs=5"] })

# The table of this commit keeps the rules, before anything is built.
expect match Behaviours.parse(written) {
	Ok(table) => Behaviours.problems(table) == []
	Err(_) => Bool.False
}
