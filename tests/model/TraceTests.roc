import star.Fuzz
import star.Model

## Tests of checking a recorded run: `Model.check_trace` over a list of
## events, `Model.check_recording` over a recording's bytes, and the parts
## of a `Model.trace_target` that need no host. Running a recording through
## a target is tested by the fixture
## `tests/targets/fixtures/modelTraceRule.roc`.
TraceTests := [].{}

## The counter of the doc comment at the top of `Model.roc`.
counter : Model.Machine(U64, [Up, Down])
counter = {
	init: 0,
	enabled: |n| if (n == 0) [Up] else if (n == 3) [Down] else [Up, Down],
	step: |n, event| match event {
		Up => n + 1
		Down => n - 1
	},
	rules: [Model.always("never above three", |n| n <= 3), Model.sometimes("reaches three", |n| n == 3)],
}

checks : { allows : U64, [Up, Down] -> Try({}, Str), finished : U64 -> Bool }
checks = { allows: Model.allows_enabled(counter), finished: |n| n == 0 }

# ---------------------------------------------------------------------------
# The examples in the doc comments of the exposed functions, word for word.
# ---------------------------------------------------------------------------

expect Model.check_trace(counter, checks, [Up, Down]).is_accepted()

expect Model.check_trace(counter, checks, [Up, Up, Up, Down, Down, Down]) == Accepted({ state: 0, reached: ["reaches three"], unreached: [] })
expect Model.check_trace(counter, checks, [Up, Down, Down]) == Refused({ at: 2, event: Down, state: 0, why: "not among the events enabled here" })
expect Model.check_trace(counter, checks, [Up, Up]) == Unfinished({ state: 2 })

expect Model.allows_enabled(counter)(0, Up) == Ok({})
expect Model.allows_enabled(counter)(0, Down) == Err("not among the events enabled here")

## One row of a counter's recorded run.
Op : { seq : U64, op : Str }

## What a recording states of itself, ahead of its rows.
Stated : { version : U64, records : Try(U64, [Null]), lost : U64, ended : U64, meta : Dict(Str, Str) }

## What a whole run recorded at the default settings states.
whole : Stated
whole = { version: 1, records: Ok(9), lost: 0, ended: 1, meta: Dict.from_list([("detail", "default"), ("payloads", "full")]) }

## A recording as `TARGET validate` saves one: a line that says what it
## states, then a line for each row. The tests write the lines here; a suite
## never needs to.
saved : Stated, List(row) -> List(U8)
	where [row.Json.Encodable([])]
saved = |stated, rows| stating({ recording: { version: stated.version, records: stated.records, lost: stated.lost, ended: stated.ended, rows: rows.len(), meta: stated.meta } }).concat(bare(rows))

## A line that holds one value.
stating : a -> List(U8)
	where [a.Json.Encodable([])]
stating = |value| "${Json.to_str(value)}\n".to_utf8()

## The rows alone, with nothing stated ahead of them.
bare : List(row) -> List(U8)
	where [row.Json.Encodable([])]
bare = |rows| rows.fold([], |bytes, row| bytes.concat(stating(row)))

## A counter's rows: one for each op, numbered from 1.
ops : List(Str) -> List(Op)
ops = |names| names.fold([], |rows, op| rows.append({ seq: rows.len() + 1, op }))

## A counter's whole recording.
recording : List(Str) -> List(U8)
recording = |names| saved(whole, ops(names))

decode : { meta : Dict(Str, Str), rows : List(Op) } -> Try(List([Up, Down]), Str)
decode = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| match row.op {
		"up" => Ok(Up)
		"down" => Ok(Down)
		other => Err("unknown op ${other}")
	},
)

config : Model.TraceTarget(U64, [Up, Down], Op)
config = { name: "counter trace", machine: counter, needs: [], decode, allows: checks.allows, finished: checks.finished }

refused : List(U8)
refused = recording(["up", "down", "down"])

expect Model.check_recording(config, refused) == Refused({ at: 2, event: Down, state: 0, why: "not among the events enabled here" })
expect decode({ meta: Dict.empty(), rows: ops(["up", "down", "left"]) }) == Err("row 3: unknown op left")

# ---------------------------------------------------------------------------
# What a recorded run is checked against
# ---------------------------------------------------------------------------

## A counter that anything may be asked of: the rules do the judging. `Down`
## from zero stays at zero, so that a step can break a rule about steps.
loose : Model.Machine(U64, [Up, Down])
loose = {
	init: 0,
	enabled: |_| [],
	step: |n, event| match event {
		Up => n + 1
		Down => if (n == 0) 0 else n - 1
	},
	rules: [
		Model.step_always("a step moves by one", |{ before, event: _, after }| after == before + 1 or before == after + 1),
		Model.always("never above three", |n| n <= 3),
		Model.sometimes("reaches three", |n| n == 3),
		Model.step_sometimes("comes down from three", |{ before, event, after: _ }| event == Down and before == 3),
		Model.sometimes("reaches two", |n| n == 2),
	],
}

anything : { allows : U64, [Up, Down] -> Try({}, Str), finished : U64 -> Bool }
anything = { allows: |_, _| Ok({}), finished: |_| Bool.True }

# `enabled` lists nothing here and is never asked.
expect Model.check_trace(loose, anything, [Up, Up, Down]).is_accepted()

# Goals are reported in the order their rules are written, whatever order the
# run met them in: this one reaches two before three.
expect Model.check_trace(loose, anything, [Up, Up, Up, Down]) == Accepted({ state: 2, reached: ["reaches three", "comes down from three", "reaches two"], unreached: [] })
expect Model.check_trace(loose, anything, [Up, Up]) == Accepted({ state: 2, reached: ["reaches two"], unreached: ["reaches three", "comes down from three"] })
expect Model.check_trace(loose, anything, []) == Accepted({ state: 0, reached: [], unreached: ["reaches three", "comes down from three", "reaches two"] })

# A rule about a step fails on its step, with the states around it.
expect Model.check_trace(loose, anything, [Up, Down, Down, Up]) == Violated({ rule: "a step moves by one", at: 2, event: Down, before: 0, after: 0 })

# A rule about a state fails in the state after the event. When one event
# breaks a rule of each kind, the rule about the state is the one named, as
# in `Model.apply`.
expect Model.check_trace(loose, anything, [Up, Up, Up, Up, Down]) == Violated({ rule: "never above three", at: 3, event: Up, before: 3, after: 4 })

jumpy : Model.Machine(U64, [Up, Down])
jumpy = { ..loose, step: |n, event| if (event == Up) n + 4 else n }

expect Model.check_trace(jumpy, anything, [Up]) == Violated({ rule: "never above three", at: 0, event: Up, before: 0, after: 4 })
expect Model.apply(jumpy, [Up]).verdict == Violated({ rule: "never above three" })

# The first state is checked before any event is read.
high : Model.Machine(U64, [Up, Down])
high = { ..loose, init: 7 }

expect Model.check_trace(high, anything, [Down]) == ViolatedAtStart({ rule: "never above three", state: 7 })
expect Model.check_trace(high, anything, []) == ViolatedAtStart({ rule: "never above three", state: 7 })

# `allows` is asked before `step`: `Down` from zero would crash this counter's
# `step`, and is refused instead.
expect Model.check_trace(counter, checks, [Down]) == Refused({ at: 0, event: Down, state: 0, why: "not among the events enabled here" })

# An `allows` of the caller's own gives each refusal its reason, and the
# verdict carries the reason of the first event refused.
strict : { allows : U64, [Up, Down] -> Try({}, Str), finished : U64 -> Bool }
strict = {
	allows: |n, event| match event {
		Down => if (n == 0) Err("the counter is at zero") else Ok({})
		Up => if (n == 3) Err("the counter is full at ${n.to_str()}") else Ok({})
	},
	finished: |n| n == 0,
}

expect Model.check_trace(counter, strict, [Up, Down, Down, Up]) == Refused({ at: 2, event: Down, state: 0, why: "the counter is at zero" })
expect Model.check_trace(counter, strict, [Up, Up, Up, Up, Down]) == Refused({ at: 3, event: Up, state: 3, why: "the counter is full at 3" })
expect Model.check_trace(counter, strict, [Up, Up, Up, Down, Down, Down]).is_accepted()

# `finished` is asked once, of the last state: a run may pass through states
# where it is false.
expect Model.check_trace(counter, checks, [Up, Up, Down, Down]).is_accepted()
expect Model.check_trace(counter, checks, []).is_accepted()
expect Model.check_trace(counter, { ..checks, finished: |n| n == 1 }, []) == Unfinished({ state: 0 })

# A failure on the way is reported, and not the unfinished end after it.
expect Model.check_trace(counter, checks, [Up, Up, Up, Up]) == Refused({ at: 3, event: Up, state: 3, why: "not among the events enabled here" })

## Rules that say nothing about one finite recording: this machine rests at
## once where `at_rest` forbids, can never reach five, and never gets there.
restless : Model.Machine(U64, [Up, Down])
restless = {
	..loose,
	rules: [
		Model.at_rest("never rests", |_| Bool.False),
		Model.always_reachable("can reach five", |n| n == 5),
		Model.eventually("gets to five", |n| n == 5),
		Model.leads_to("one leads to five", |n| n == 1, |n| n == 5),
		Model.weakly_fair("up is taken", |event| event == Up),
		Model.strongly_fair("down is taken", |event| event == Down),
		Model.sometimes("reaches one", |n| n == 1),
	],
}

expect Model.check_trace(restless, anything, [Up]) == Accepted({ state: 1, reached: ["reaches one"], unreached: [] })
expect Model.check_trace(restless, anything, []) == Accepted({ state: 0, reached: [], unreached: ["reaches one"] })
expect Model.apply(restless, [Up]).verdict == Deadlock({ rule: "never rests" })

# A verdict is matched like any other tag union.
told : Model.TraceVerdict(U64, [Up, Down]) -> Str
told = |found| match found {
	Accepted({ reached, .. }) => "accepted, ${reached.len().to_str()} goals reached"
	Violated({ rule, at, .. }) => "event ${at.to_str()} broke ${rule}"
	ViolatedAtStart({ rule, .. }) => "the machine starts outside ${rule}"
	Refused({ at, why, .. }) => "event ${at.to_str()} was refused: ${why}"
	Unfinished(_) => "unfinished"
	Incomplete({ lost, ended }) => "incomplete: lost ${lost.to_str()}, ended ${Str.inspect(ended)}"
	Unreadable(problem) => "unreadable: ${problem}"
}

expect told(Model.check_recording(config, saved({ ..whole, lost: 2 }, ops(["up", "down"])))) == "incomplete: lost 2, ended True"
expect told(Model.check_recording(config, recording(["up", "left"]))) == "unreadable: row 2: unknown op left"
expect told(Model.check_trace(loose, anything, [Up, Up, Up])) == "accepted, 2 goals reached"
expect told(Model.check_trace(loose, anything, [Down])) == "event 0 broke a step moves by one"
expect told(Model.check_trace(high, anything, [])) == "the machine starts outside never above three"
expect told(Model.check_trace(counter, checks, [Down])) == "event 0 was refused: not among the events enabled here"
expect told(Model.check_trace(counter, checks, [Up])) == "unfinished"

# Goals that share a name are told apart as `Model.goals` tells them.
twins : Model.Machine(U64, [Up, Down])
twins = { ..loose, rules: [Model.sometimes("reaches", |n| n == 1), Model.sometimes("reaches", |n| n == 2)] }

expect Model.check_trace(twins, anything, [Up]) == Accepted({ state: 1, reached: ["reaches [rule 1]"], unreached: ["reaches [rule 2]"] })
expect Model.goals(twins) == ["reaches [rule 1]", "reaches [rule 2]"]

# ---------------------------------------------------------------------------
# A recording's verdict
# ---------------------------------------------------------------------------

# A whole recording is checked as its events are by `check_trace`.
expect Model.check_recording(config, recording(["up", "up", "up", "down", "down", "down"])) == Accepted({ state: 0, reached: ["reaches three"], unreached: [] })
expect Model.check_recording(config, recording(["up", "down"])) == Accepted({ state: 0, reached: [], unreached: ["reaches three"] })
expect Model.check_recording(config, recording(["up", "down"])).is_accepted()
expect Model.check_recording(config, recording(["up", "up", "up", "up"])) == Refused({ at: 3, event: Up, state: 3, why: "not among the events enabled here" })
expect Model.check_recording(config, recording(["up", "up"])) == Unfinished({ state: 2 })
expect Model.check_recording({ ..config, machine: jumpy, allows: anything.allows }, recording(["up"])) == Violated({ rule: "never above three", at: 0, event: Up, before: 0, after: 4 })
expect Model.check_recording({ ..config, machine: high, allows: anything.allows }, recording(["down"])) == ViolatedAtStart({ rule: "never above three", state: 7 })

# The number of records the source holds need not be known.
expect Model.check_recording(config, saved({ ..whole, records: Err(Null) }, ops(["up", "down"]))).is_accepted()

# `map_rows` numbers the rows from 1, and gives every row's event in order.
expect Model.map_rows(["a", "b"], |name| Ok(name.concat("!"))) == Ok(["a!", "b!"])
expect Model.map_rows(["a", "b", "c"], |name| if (name == "a") Ok(name) else Err("not a: ${name}")) == Err("row 2: not a: b")
expect Model.map_rows([], |name| if (name == "a") Ok(name) else Err("never asked")) == Ok([])

# ---------------------------------------------------------------------------
# A recording that is not the whole run is never given to the machine
# ---------------------------------------------------------------------------

## A recording the counter accepts when it is whole, stating this instead.
under : { lost : U64, ended : U64 } -> List(U8)
under = |{ lost, ended }| saved({ ..whole, lost, ended }, ops(["up", "down"]))

expect Model.check_recording(config, under({ lost: 0, ended: 1 })).is_accepted()
expect Model.check_recording(config, under({ lost: 3, ended: 1 })) == Incomplete({ lost: 3, ended: Bool.True })
expect Model.check_recording(config, under({ lost: 0, ended: 0 })) == Incomplete({ lost: 0, ended: Bool.False })
expect Model.check_recording(config, under({ lost: 1, ended: 0 })) == Incomplete({ lost: 1, ended: Bool.False })
expect !Model.check_recording(config, under({ lost: 1, ended: 1 })).is_accepted()

# `ended` is 0 or 1, and no other number is taken for either.
expect Model.check_recording(config, under({ lost: 0, ended: 2 })) == Unreadable("the recording's header gives ended as 2, which is neither 0 nor 1")

# An incomplete recording is told as that whatever follows its header, and
# whatever the machine needs: the rows are not read.
expect Model.check_recording(config, saved({ ..whole, lost: 1 }, ["not", "rows"])) == Incomplete({ lost: 1, ended: Bool.True })
expect Model.check_recording(config, under({ lost: 1, ended: 1 }).append(0xFF)) == Incomplete({ lost: 1, ended: Bool.True })
expect Model.check_recording({ ..config, needs: [("detail", ["debug"])] }, under({ lost: 0, ended: 0 })) == Incomplete({ lost: 0, ended: Bool.False })

# ---------------------------------------------------------------------------
# A recording that does not state its integrity is unreadable
# ---------------------------------------------------------------------------

## What every recording without a header is told.
advice : Str
advice = "`TARGET validate` writes that when it saves a recording, from the `trace_integrity` view of the database it reads, so save the recording again with it"

headless : Model.TraceVerdict(U64, [Up, Down])
headless = Unreadable("the recording does not state its integrity: it does not begin with a recording's header. ${advice}")

# Rows alone, which the counter would accept, are not a recording. Nor are
# bytes that are no recording.
expect Model.check_recording(config, bare(ops(["up", "down"]))) == headless
expect Model.check_recording(config, "seq,op\n1,up\n2,down\n".to_utf8()) == headless
expect Model.check_recording(config, [0xFF, 0x00, 0x13]) == headless
expect Model.check_recording(config, []) == Unreadable("the recording does not state its integrity: the file is empty. ${advice}")

# A header that leaves out a part states nothing, and what follows the rows
# is not a header.
expect Model.check_recording(config, stating({ recording: { version: 1.U64, records: 9.U64, ended: 1.U64, meta: whole.meta } }).concat(bare(ops(["up", "down"])))) == headless
expect Model.check_recording(config, stating({ recording: { version: 1.U64, records: 9.U64, lost: 0.U64, ended: "yes", meta: whole.meta } }).concat(bare(ops(["up", "down"])))) == headless
expect Model.check_recording(config, bare(ops(["up", "down"])).concat(stating({ recording: whole }))) == headless

# Two recordings joined into one file are not one recording.
expect Model.check_recording(config, recording(["up"]).concat(recording(["down"]))) == Unreadable("row 2: a second header, so the file holds more than one recording")

# A header of a version this platform does not know is not guessed at.
expect Model.check_recording(config, saved({ ..whole, version: 2 }, ops(["up", "down"]))) == Unreadable("the recording's header has version 2, and this platform reads version 1")

# A header counts its rows, and a file that holds another number was cut
# or changed after it was saved. A header without the count cannot say.
counting : U64, List(Str) -> List(U8)
counting = |count, names| stating({ recording: { version: 1.U64, records: 9.U64, lost: 0.U64, ended: 1.U64, meta: whole.meta, rows: count } }).concat(bare(ops(names)))

expect Model.check_recording(config, counting(2, ["up", "down"])).is_accepted()
expect Model.check_recording(config, counting(4, ["up", "down"])) == Unreadable("the recording counts 4 rows and holds 2, so the file was cut or changed after it was saved")
expect Model.check_recording(config, counting(1, ["up", "down"])) == Unreadable("the recording counts 1 row and holds 2, so the file was cut or changed after it was saved")
expect Model.check_recording(config, stating({ recording: whole }).concat(bare(ops(["up", "down"])))) == Unreadable("the recording does not count its rows, so nothing says whether a row was removed from the file after it was saved. `TARGET validate` writes the count, so save the recording again with it")

# A file cut inside a row is told as that, with the row.
expect Model.check_recording(config, recording(["up", "down"]).drop_last(2)) == Unreadable("row 2: not a whole row, so the file was cut or damaged after it was saved")
expect Model.check_recording(config, recording(["up", "down"]).concat("{\"seq\":3,".to_utf8())) == Unreadable("row 3: not a whole row, so the file was cut or damaged after it was saved")

# The line feed that ends the last row may be missing, and a blank line is
# no row.
expect Model.check_recording(config, recording(["up", "down"]).drop_last(1)).is_accepted()
expect Model.check_recording(config, recording(["up", "down"]).concat("\n\n".to_utf8())).is_accepted()

# Text after a row on its line, and two columns of one name, are refused.
expect Model.check_recording(config, recording(["up", "down"]).drop_last(1).concat(" x\n".to_utf8())) == Unreadable("row 2: text follows the row on its line, so the file was changed after it was saved")
expect Model.check_recording(config, saved(whole, ops(["up"])).drop_last("{\"seq\":1,\"op\":\"up\"}\n".to_utf8().len()).concat("{\"seq\":1,\"op\":\"up\",\"seq\":2}\n".to_utf8())) == Unreadable("the query selects two columns named seq; give one another name with AS")

# ---------------------------------------------------------------------------
# What the machine needs of the recording's settings
# ---------------------------------------------------------------------------

## The counter's recording made at these settings.
made_at : List((Str, Str)) -> List(U8)
made_at = |meta| saved({ ..whole, meta: Dict.from_list(meta) }, ops(["up", "down"]))

needing : List((Str, List(Str))), List((Str, Str)) -> Model.TraceVerdict(U64, [Up, Down])
needing = |needs, meta| Model.check_recording({ ..config, needs }, made_at(meta))

expect needing([("detail", ["debug"])], [("detail", "debug"), ("payloads", "hashed")]).is_accepted()
expect needing([("detail", ["debug"])], [("detail", "default"), ("payloads", "full")]) == Unreadable("the recording's detail is \"default\", and this machine needs \"debug\"")
expect needing([("detail", ["debug", "frames"])], [("detail", "frames")]).is_accepted()
expect needing([("detail", ["debug", "frames"])], [("detail", "default")]) == Unreadable("the recording's detail is \"default\", and this machine needs \"debug\" or \"frames\"")
expect needing([("detail", ["a", "b", "c"])], [("detail", "d")]) == Unreadable("the recording's detail is \"d\", and this machine needs \"a\", \"b\" or \"c\"")

# Every entry must hold, and the first that does not is the one named.
expect needing([("detail", ["debug"]), ("payloads", ["full"])], [("detail", "debug"), ("payloads", "full")]).is_accepted()
expect needing([("detail", ["debug"]), ("payloads", ["full"])], [("detail", "debug"), ("payloads", "hashed")]) == Unreadable("the recording's payloads is \"hashed\", and this machine needs \"full\"")
expect needing([("detail", ["debug"]), ("payloads", ["full"])], [("detail", "default"), ("payloads", "hashed")]) == Unreadable("the recording's detail is \"default\", and this machine needs \"debug\"")

# A recording that does not state a setting was not made at an accepted one.
expect needing([("detail", ["debug"])], [("payloads", "full")]) == Unreadable("the recording does not state its detail, and this machine needs \"debug\"")
expect needing([("detail", ["debug"])], []) == Unreadable("the recording does not state its detail, and this machine needs \"debug\"")

# An entry that accepts no value accepts no recording.
expect needing([("detail", [])], [("detail", "debug")]) == Unreadable("the recording's detail is \"debug\", and this machine accepts no value of it")

# The settings are checked before the rows are read and before `decode`.
expect Model.check_recording({ ..config, needs: [("detail", ["debug"])] }, saved(whole, ["not", "rows"])) == Unreadable("the recording's detail is \"default\", and this machine needs \"debug\"")

# `decode` is given the recording's settings by key. The platform acts on
# none of them but those `needs` lists.
by_setting : Model.TraceTarget(U64, [Up, Down], Op)
by_setting = {
	..config,
	decode: |{ meta, rows }| match (meta.get("host_os"), meta.len()) {
		(Ok("windows"), 2) => decode({ meta, rows })
		(Ok(other), count) => Err("the machine is for windows, and the run was on ${other}, of ${count.to_str()} settings")
		(Err(_), _) => Err("the recording does not say which system it ran on")
	},
}

expect Model.check_recording(by_setting, made_at([("host_os", "windows"), ("payload_encoding", "cbor")])).is_accepted()
expect Model.check_recording(by_setting, made_at([("host_os", "linux")])) == Unreadable("the machine is for windows, and the run was on linux, of 1 settings")
expect Model.check_recording(by_setting, made_at([])) == Unreadable("the recording does not say which system it ran on")

# ---------------------------------------------------------------------------
# A recording with nothing to check is never accepted
# ---------------------------------------------------------------------------

# The counter's machine accepts no events at all, and a recording with none
# is still not accepted: it has a header and no rows.
expect Model.check_trace(counter, checks, []).is_accepted()
expect Model.check_recording(config, recording([])) == Unreadable("the recording holds no rows, so the query selected nothing for the machine to check")

# Nor is one whose rows `decode` makes no events of.
expect Model.check_recording({ ..config, decode: |_| Ok([]) }, recording(["up", "down"])) == Unreadable("`decode` made no events of 2 rows, and a run with no events breaks no rule")
expect Model.check_recording({ ..config, decode: |{ meta: _, rows }| Ok(rows.keep_if(|row| row.op == "up").map(|_| Up)) }, recording(["down"])) == Unreadable("`decode` made no events of 1 row, and a run with no events breaks no rule")

# What `decode` refuses is unreadable, for its reason.
expect Model.check_recording(config, recording(["up", "left", "down"])) == Unreadable("row 2: unknown op left")

# ---------------------------------------------------------------------------
# Reading a recording's rows, column by column
# ---------------------------------------------------------------------------

## The rows a whole recording holds, as `decode` is given them, or the
## reason the recording is unreadable. The machine keeps every row.
rows_in : List(U8) -> Try(List(row), Str)
	where [row.Model.Columns]
rows_in = |bytes| {
	found = Model.check_recording(
		{
			name: "rows",
			machine: { init: [], enabled: |_| [], step: |earlier, row| earlier.append(row), rules: [] },
			needs: [],
			decode: |{ meta: _, rows }| Ok(rows),
			allows: |_, _| Ok({}),
			finished: |_| Bool.True,
		},
		bytes,
	)
	match found {
		Accepted({ state, .. }) => Ok(state)
		Unreadable(problem) => Err(problem)
		_ => Err("another verdict")
	}
}

## A BLOB's bytes.
bytes_of : List(U8) -> List(U8)
bytes_of = |bytes| bytes

## Rows of any shape read as the counter's.
as_ops : List(row) -> Try(List(Op), Str)
	where [row.Json.Encodable([])]
as_ops = |rows| rows_in(saved(whole, rows))

## Rows of any shape after one row that is the counter's.
after_up : List(row) -> Try(List(Op), Str)
	where [row.Json.Encodable([])]
after_up = |rows| rows_in(recording(["up"]).concat(bare(rows)))

expect as_ops([{ seq: 1.U64, op: "up" }, { seq: 2.U64, op: "down" }]) == Ok([{ seq: 1, op: "up" }, { seq: 2, op: "down" }])

# Columns the row does not name are skipped, in any order.
expect as_ops([{ op: "up", ts_ns: 7.U64, seq: 1.U64, payload: bytes_of([1, 2]), thread: 1.I64 }]) == Ok([{ seq: 1, op: "up" }])

# A column the query does not select is named with those it does.
expect as_ops([{ seq: 1.U64, name: "up" }]) == Err("the query selects no column named op; it selects name, seq")

# A value of the wrong type is named by its row and column, with the type
# of the field and what the column holds.
expect after_up([{ seq: "2", op: "down" }]) == Err("row 2, column seq: expected U64, found TEXT \"2\"")
expect as_ops([{ seq: 1.U64, op: 7.U64 }]) == Err("row 1, column op: expected Str, found INTEGER 7")
expect as_ops([{ seq: -1.I64, op: "up" }]) == Err("row 1, column seq: expected U64, found INTEGER -1")
expect as_ops([{ seq: 1.5.Dec, op: "up" }]) == Err("row 1, column seq: expected U64, found REAL 1.5")
expect as_ops([{ seq: 1.U64, op: bytes_of([0xFF]) }]) == Err("row 1, column op: expected Str, found BLOB x'ff'")
expect after_up([{ seq: 2.U64, op: 0.U64 }]) == Err("row 2, column op: expected Str, found INTEGER 0")

# A NULL in a column whose field takes none says how a field takes one.
absent : Try(U64, [Null])
absent = Err(Null)

expect as_ops([{ seq: Ok(1), op: "up" }, { seq: Ok(2), op: "up" }, { seq: absent, op: "up" }]) == Err("row 3, column seq: expected U64, found NULL; a column that can be NULL has the type Try(U64, [Null])")

# What is not a row at all is told as that.
expect as_ops(["up"]) == Err("row 1: found TEXT \"up\" where a row was due")

# A column that can be NULL reads into a `Try`: NULL is `Err(Null)` and a
# value is `Ok`. A row without the column at all is still an error.
Nullable : { seq : U64, span : Try(U64, [Null]) }

spans : List(row) -> Try(List(Nullable), Str)
	where [row.Json.Encodable([])]
spans = |rows| rows_in(saved(whole, rows))

expect spans([{ seq: 1.U64, span: absent }, { seq: 2.U64, span: Ok(1) }]) == Ok([{ seq: 1, span: Err(Null) }, { seq: 2, span: Ok(1) }])
expect spans([{ seq: 1.U64 }]) == Err("the query selects no column named span; it selects seq")
expect spans([{ seq: 1.U64, span: "one" }]) == Err("row 1, column span: expected U64, found TEXT \"one\"")

# Each SQL type reads into the Roc types that hold it: INTEGER into an
# integer type it fits, into `Bool` when it is 0 or 1 and into `F64` or
# `Dec` when that is exact; REAL into `F64` or `Dec`; TEXT into `Str`; BLOB
# into `List(U8)`.
Typed : { tiny : U8, small : I16, wide : I64, on : Bool, ratio : F64, price : Dec, count : F64, name : Str, data : List(U8) }

typed : List(row) -> Try(List(Typed), Str)
	where [row.Json.Encodable([])]
typed = |rows| rows_in(saved(whole, rows))

Sent : { tiny : I64, small : I64, wide : I64, on : I64, ratio : Dec, price : Dec, count : I64, name : Str, data : List(U8) }

sent : Sent
sent = { tiny: 255, small: -32_768, wide: -9_223_372_036_854_775_808, on: 1, ratio: 0.25, price: 1.5, count: 3, name: "caf\u(e9)", data: bytes_of([0, 255]) }

expect typed([sent]) == Ok([{ tiny: 255, small: -32_768, wide: -9_223_372_036_854_775_808, on: Bool.True, ratio: 0.25, price: 1.5, count: 3, name: "caf\u(e9)", data: [0, 255] }])

# An INTEGER that does not fit its field is told with the field's type.
expect typed([{ ..sent, tiny: 256 }]) == Err("row 1, column tiny: expected U8, found INTEGER 256")
expect typed([{ ..sent, small: 32_768 }]) == Err("row 1, column small: expected I16, found INTEGER 32768")
expect typed([{ ..sent, on: 2 }]) == Err("row 1, column on: expected Bool, found INTEGER 2")
expect typed([{ ..sent, count: 9_007_199_254_740_993 }]) == Err("row 1, column count: expected F64, found INTEGER 9007199254740993")

# The bytes of a BLOB arrive whole, and so does text.
Held : { seq : U64, payload : List(U8), note : Str }

held : List(row) -> Try(List(Held), Str)
	where [row.Json.Encodable([])]
held = |rows| rows_in(saved(whole, rows))

every_byte : List(U8)
every_byte = List.repeat(0, 256).fold([], |bytes, _| bytes.append(bytes.len().to_u8_wrap()))

expect held([{ seq: 1.U64, payload: bytes_of(every_byte), note: "line\nbreak \"quoted\" \u(1F600)" }]) == Ok([{ seq: 1, payload: every_byte, note: "line\nbreak \"quoted\" \u(1F600)" }])
expect held([{ seq: 1.U64, payload: bytes_of([]), note: "" }]) == Ok([{ seq: 1, payload: [], note: "" }])
expect Model.trace_target(config).show(saved(whole, [{ seq: 1.U64, op: bytes_of(every_byte) }])).ends_with("\n1: op: BLOB x'000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f...' of 256 bytes, seq: INTEGER 1")
# A text with a line break in it is still one line of what `show` prints.
expect Model.trace_target(config).show(saved(whole, [{ seq: 1.U64, op: "two\nlines" }])).ends_with("\n1: op: TEXT \"two\\nlines\", seq: INTEGER 1")
expect held([{ seq: 1.U64, payload: "text", note: "" }]) == Err("row 1, column payload: expected List(U8), found TEXT \"text\"")

# ---------------------------------------------------------------------------
# A value the app encoded
# ---------------------------------------------------------------------------

# The platform does not read inside a column. A value an app encoded arrives
# as the text or the bytes the platform stored, and `decode` reads it with
# the format the platform wrote: here the builtin `Json` for a TEXT column,
# and for a BLOB a format of the platform's own, one byte for each action.
Action : [Add({ item : Str }), Checkout]

as_text : { meta : Dict(Str, Str), rows : List({ seq : U64, payload : Str }) } -> Try(List(Action), Str)
as_text = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| {
		action : Try(Action, [InvalidJson(Str)])
		action = Json.parse(row.payload)
		action.map_err(|InvalidJson(problem)| "the payload is not an action: ${problem}")
	},
)

as_bytes : { meta : Dict(Str, Str), rows : List({ seq : U64, payload : List(U8) }) } -> Try(List(Action), Str)
as_bytes = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| {
		match row.payload {
			[1, .. as item] => Str.from_utf8(item).map_ok(|name| Add({ item: name })).map_err(|_| "the payload is not an action")
			[2] => Ok(Checkout)
			_ => Err("the payload is not an action")
		}
	},
)

text_rows : List({ seq : U64, payload : Str })
text_rows = [{ seq: 4, payload: "{\"Add\":{\"item\":\"tea\"}}" }, { seq: 6, payload: "\"Checkout\"" }]

byte_rows : List({ seq : U64, payload : List(U8) })
byte_rows = [{ seq: 4, payload: [1, 't', 'e', 'a'] }, { seq: 6, payload: [2] }]

expect as_text({ meta: Dict.empty(), rows: text_rows }) == Ok([Add({ item: "tea" }), Checkout])
expect as_bytes({ meta: Dict.empty(), rows: byte_rows }) == Ok([Add({ item: "tea" }), Checkout])
expect as_text({ meta: Dict.empty(), rows: text_rows.append({ seq: 9, payload: "{\"Discount\":50}" }) }) == Err("row 3: the payload is not an action: Invalid JSON")
expect as_bytes({ meta: Dict.empty(), rows: [{ seq: 4, payload: [0xFF] }] }) == Err("row 1: the payload is not an action")

# Both routes through a recording: the column's text and bytes are what the
# platform stored.
kept : List(Action) -> Model.Machine(List(Action), Action)
kept = |_| { init: [], enabled: |_| [], step: |actions, action| actions.append(action), rules: [] }

expect Model.check_recording({ name: "text", machine: kept([]), needs: [("payload_encoding", ["json"])], decode: as_text, allows: |_, _| Ok({}), finished: |_| Bool.True }, saved({ ..whole, meta: Dict.from_list([("payload_encoding", "json")]) }, text_rows)) == Accepted({ state: [Add({ item: "tea" }), Checkout], reached: [], unreached: [] })
expect Model.check_recording({ name: "bytes", machine: kept([]), needs: [("payload_encoding", ["tagged"])], decode: as_bytes, allows: |_, _| Ok({}), finished: |_| Bool.True }, saved({ ..whole, meta: Dict.from_list([("payload_encoding", "tagged")]) }, byte_rows)) == Accepted({ state: [Add({ item: "tea" }), Checkout], reached: [], unreached: [] })

# ---------------------------------------------------------------------------
# A recording as a target's input
# ---------------------------------------------------------------------------

traced = Model.trace_target(config)

pinned = Model.trace_target({
	name: "counter trace with a run",
	machine: counter,
	needs: [("detail", ["default"])],
	decode,
	allows: checks.allows,
	finished: checks.finished,
	examples: [Fuzz.saved({ name: "up to three and back", revision: "1", bytes: recording(["up", "up", "up", "down", "down", "down"]) })],
})

# The target is named, declares the machine's goals, and has the examples it
# was given: none unless some are declared.
expect traced.name() == "counter trace"
expect traced.goals() == ["reaches three"]
expect traced.example_count() == 0
expect pinned.example_count() == 1
expect pinned.example(0).name == "up to three and back"
expect Model.check_recording(config, pinned.example(0).bytes).is_accepted()

## What `show` says first of every recording made at the default settings.
states : Str
states = "states: version 1, 9 records, 0 lost, the run ended\nmeta: detail: \"default\", payloads: \"full\""

# `show` gives the verdict, what the recording states, every row as it was
# saved and every decoded event beside its index. An accepted recording's
# line counts the goals it reached and names the others, so a run that
# reached none says so.
expect traced.show(recording(["up", "down"])) == "recording accepted: reached none of 1 goals; not reached: \"reaches three\"\n${states}\n2 rows\n1: op: TEXT \"up\", seq: INTEGER 1\n2: op: TEXT \"down\", seq: INTEGER 2\n2 events\n0: Up\n1: Down"
expect traced.show(recording(["up", "up", "up", "down", "down", "down"])).starts_with("recording accepted: reached 1 of 1 goals\n${states}\n6 rows\n1: op: TEXT \"up\", seq: INTEGER 1\n")
expect Model.trace_target({ ..config, machine: loose, allows: anything.allows, finished: anything.finished }).show(recording(["up", "up"])).starts_with("recording accepted: reached 1 of 3 goals; not reached: \"reaches three\", \"comes down from three\"\n")
expect Model.trace_target({ ..config, machine: { ..counter, rules: [] } }).show(recording(["up", "down"])).starts_with("recording accepted: the machine has no goals\n")

# A rejection is the line the target fails with.
expect traced.show(recording(["up", "down", "down"])) == "recording rejected: Refused({ at: 2, why: \"not among the events enabled here\" }) of 3 events; event 2: Down; state: 0\n${states}\n3 rows\n1: op: TEXT \"up\", seq: INTEGER 1\n2: op: TEXT \"down\", seq: INTEGER 2\n3: op: TEXT \"down\", seq: INTEGER 3\n3 events\n0: Up\n1: Down\n2: Down"
expect traced.show(recording(["up"])).starts_with("recording rejected: Unfinished after 1 event; state: 1\n")

# A recording the machine was not given is still shown whole, under the
# line the target fails with: its rows are what there is to look at.
expect traced.show(under({ lost: 3, ended: 1 })) == "recording incomplete: lost 3 of 12 records\nstates: version 1, 9 records, 3 lost, the run ended\nmeta: detail: \"default\", payloads: \"full\"\n2 rows\n1: op: TEXT \"up\", seq: INTEGER 1\n2: op: TEXT \"down\", seq: INTEGER 2"
expect traced.show(under({ lost: 0, ended: 0 })).starts_with("recording incomplete: the run did not end\nstates: version 1, 9 records, 0 lost, the run did not end\n")
expect traced.show(under({ lost: 1, ended: 0 })).starts_with("recording incomplete: lost 1 of 10 records, and the run did not end\n")
expect traced.show(saved({ ..whole, records: Err(Null), lost: 1 }, ops(["up"]))).starts_with("recording incomplete: lost 1 record\nstates: version 1, an unknown number of records, 1 lost, the run ended\n")
expect pinned.show(made_at([("detail", "debug")])).starts_with("recording unreadable: the recording's detail is \"debug\", and this machine needs \"default\"\nstates: version 1, 9 records, 0 lost, the run ended\nmeta: detail: \"debug\"\n2 rows\n")
expect traced.show(recording(["up", "left"])).starts_with("recording unreadable: row 2: unknown op left\n")

# Rows that do not read into the row's type are shown as they were saved,
# under the reason.
expect traced.show(saved(whole, [{ seq: "1", op: "up" }])) == "recording unreadable: row 1, column seq: expected U64, found TEXT \"1\"\n${states}\n1 row\n1: op: TEXT \"up\", seq: TEXT \"1\""
expect traced.show(saved(whole, [{ seq: 1.U64, op: bytes_of([1, 2, 3]), at: 1.5.Dec, gone: absent }])) == "recording unreadable: row 1, column op: expected Str, found BLOB x'010203'\n${states}\n1 row\n1: at: REAL 1.5, gone: NULL, op: BLOB x'010203', seq: INTEGER 1"

# Bytes that are no recording are shown as the reason alone.
expect traced.show(bare(ops(["up"]))) == "recording unreadable: the recording does not state its integrity: it does not begin with a recording's header. ${advice}"
