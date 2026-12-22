import cli.Path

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
		setup : Try(List(Step), [Missing]),
		run : List(Str),
		event : Try({ after : Str, do : Str }, [Missing]),
		exit : I32,
		prints : Try(List(Str), [Missing]),
		not_prints : Try(List(Str), [Missing]),
		state : Try(List(RecordedFact), [Missing]),
		files : Try(List(FileFact), [Missing]),
		requests : Try(List(Request), [Missing]),
		not_on : Try({ windows : Str }, [Missing]),
		known_defect : Try({ waits_for : Str, shows : Str }, [Missing]),
	}

	Program : { name : Str, source : Str, options : List(Str), budget_ms : U64 }

	Table : { schema : U64, budget_ms : U64, programs : List(Program), rows : List(Row), without_row : List({ id : Str, promise : Str, because : Str }) }

	load! : Path => Try(Table, _)
	load! = |root| {
		table : Table
		table = Json.parse(Path.read_utf8!(Path.join(root, "tests/behaviours.json"))?).map_err(|err| InvalidBehaviours(err))?
		if (table.schema == 1) Ok(table) else Err(InvalidBehaviours(UnknownSchema))
	}

	name : Row -> Str
	name = |row| match row.case {
		Ok(case) => "${row.id} ${case}"
		Err(Missing) => row.id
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
			if row.budget_ms == 0 or row.budget_ms > 10_000 {
				$found = $found.append("${this}: a row takes at most 10 seconds")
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
		total = table.rows.fold(0, |sum, row| sum + row.budget_ms) + table.programs.fold(0, |sum, program| sum + program.budget_ms)
		if (total > table.budget_ms) $found.append("the rows and programs may take ${total.to_str()} ms, and the table ${table.budget_ms.to_str()} ms") else $found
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

expect problems_of([passes, a_row("A-01", "bad", "fails")]) == []

# A verdict alone, or beside the same verdict, proves nothing.
expect problems_of([passes]) == ["A-01 good: no twin has the opposite verdict"]

expect problems_of([a_row("A-01", "bad", "fails"), a_row("A-01", "open", "not judged")]) == ["A-01 bad: no twin has the opposite verdict"]

# A twin of another promise counts only when it is named.
expect problems_of([a_row("A-02", "bad", "fails"), passes, a_row("A-01", "bad", "fails")]) == ["A-02 bad: no twin has the opposite verdict", "the rows and programs may take 6000 ms, and the table 5000 ms"]

expect problems_of([{ ..a_row("A-02", "bad", "fails"), twin: Ok("A-01 good") }, { ..passes, twin: Ok("A-02 bad") }]) == []

expect problems_of([a_row("A-01", "", "does"), a_row("A-01", "", "does")]) == ["A-01 : two rows have this name", "A-01 : two rows have this name"]

expect problems_of([{ ..a_row("A-01", "slow", "does"), program: "none", budget_ms: 11_000 }]) == ["A-01 slow: a row takes at most 10 seconds", "A-01 slow: no program is called none", "the rows and programs may take 14000 ms, and the table 5000 ms"]

expect problems_of([a_row("A-01", "odd", "maybe")]) == ["A-01 odd: unknown verdict maybe"]
