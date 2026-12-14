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

## A recording's header line. `meta` is the text between the braces.
header : { records : Str, lost : U64, ended : U64, meta : Str } -> Str
header = |{ records, lost, ended, meta }| "{\"recording\":{\"version\":1,\"records\":${records},\"lost\":${lost.to_str()},\"ended\":${ended.to_str()},\"meta\":{${meta}}}}\n"

## The header of a whole run recorded at the default settings.
whole : Str
whole = header({ records: "9", lost: 0, ended: 1, meta: "\"detail\":\"default\",\"payloads\":\"full\"" })

## A counter's recording: `head`, then one row for each op.
recording_under : Str, List(Str) -> List(U8)
recording_under = |head, ops| {
	var $lines = [head]
	for op in ops {
		$lines = $lines.append("{\"seq\":${$lines.len().to_str()},\"op\":\"${op}\"}\n")
	}
	Str.join_with($lines, "").to_utf8()
}

recording : List(Str) -> List(U8)
recording = |ops| recording_under(whole, ops)

decode : { meta : Dict(Str, Str), rows : List(Op) } -> Try(List([Up, Down]), Str)
decode = |{ meta: _, rows }| rows.map_try(
	|row| match row.op {
		"up" => Ok(Up)
		"down" => Ok(Down)
		other => Err("row ${row.seq.to_str()}: unknown op ${other}")
	},
)

config : Model.TraceTarget(U64, [Up, Down], Op)
config = { name: "counter trace", machine: counter, needs: [], decode, allows: checks.allows, finished: checks.finished }

refused : List(U8)
refused = recording(["up", "down", "down"])

expect Model.check_recording(config, refused) == Refused({ at: 2, event: Down, state: 0, why: "not among the events enabled here" })

Action : [Add({ item : Str }), Checkout]

action : Str -> Try(Action, Str)
action = |payload| Model.json_text(payload)

expect action("{\"Add\":{\"item\":\"tea\"}}") == Ok(Add({ item: "tea" }))
expect action("\"Checkout\"") == Ok(Checkout)
expect action("{\"Discount\":50}") == Err("Invalid JSON (Discount: number): {\"Discount\":50}")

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

expect told(Model.check_recording(config, recording_under(header({ records: "9", lost: 2, ended: 1, meta: "" }), ["up", "down"]))) == "incomplete: lost 2, ended True"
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

# The number of records the header counts need not be known.
expect Model.check_recording(config, recording_under(header({ records: "null", lost: 0, ended: 1, meta: "" }), ["up", "down"])).is_accepted()

# ---------------------------------------------------------------------------
# A recording that is not the whole run is never given to the machine
# ---------------------------------------------------------------------------

## The same recording under another header: one the counter accepts when
## the header says it is whole.
under : { lost : U64, ended : U64 } -> List(U8)
under = |{ lost, ended }| recording_under(header({ records: "9", lost, ended, meta: "" }), ["up", "down"])

expect Model.check_recording(config, under({ lost: 0, ended: 1 })).is_accepted()
expect Model.check_recording(config, under({ lost: 3, ended: 1 })) == Incomplete({ lost: 3, ended: Bool.True })
expect Model.check_recording(config, under({ lost: 0, ended: 0 })) == Incomplete({ lost: 0, ended: Bool.False })
expect Model.check_recording(config, under({ lost: 1, ended: 0 })) == Incomplete({ lost: 1, ended: Bool.False })
expect !Model.check_recording(config, under({ lost: 1, ended: 1 })).is_accepted()

# `ended` is 0 or 1, and no other number is taken for either.
expect Model.check_recording(config, under({ lost: 0, ended: 2 })) == Unreadable("the recording's header gives ended as 2, which is neither 0 nor 1")

# An incomplete recording is told as that whatever its rows hold, and
# whatever the machine needs: the rows are not read.
expect Model.check_recording(config, "${header({ records: "9", lost: 1, ended: 1, meta: "" })}not a row\n".to_utf8()) == Incomplete({ lost: 1, ended: Bool.True })
expect Model.check_recording({ ..config, needs: [("detail", ["debug"])] }, under({ lost: 0, ended: 0 })) == Incomplete({ lost: 0, ended: Bool.False })

# ---------------------------------------------------------------------------
# A recording that does not state its integrity is unreadable
# ---------------------------------------------------------------------------

## What every recording without a header is told.
advice : Str
advice = "`TARGET validate` writes that line when it saves a recording, from the `trace_integrity` view of the database it reads, so save the recording again with it"

# Rows alone, which the counter would accept, are not a recording.
expect Model.check_recording(config, "{\"seq\":1,\"op\":\"up\"}\n{\"seq\":2,\"op\":\"down\"}\n".to_utf8()) == Unreadable("the recording does not state its integrity: line 1 is not a recording's header (Missing field: recording). ${advice}: {\"seq\":1,\"op\":\"up\"}")
expect Model.check_recording(config, []) == Unreadable("the recording does not state its integrity: the file is empty. A recording's first line is its header, and ${advice}")
expect Model.check_recording(config, "\n \n".to_utf8()) == Unreadable("the recording does not state its integrity: the file is empty. A recording's first line is its header, and ${advice}")
expect Model.check_recording(config, "not json\n".to_utf8()) == Unreadable("the recording does not state its integrity: line 1 is not a recording's header (Invalid JSON). ${advice}: not json")

# A header that leaves out a part states nothing, and a header after the
# first row is not one.
expect Model.check_recording(config, "{\"recording\":{\"version\":1,\"records\":9,\"ended\":1,\"meta\":{}}}\n{\"seq\":1,\"op\":\"up\"}\n".to_utf8()) == Unreadable("the recording does not state its integrity: line 1 is not a recording's header (Missing field: lost). ${advice}: {\"recording\":{\"version\":1,\"records\":9,\"ended\":1,\"meta\":{}}}")
expect Model.check_recording(config, "{\"recording\":{\"version\":1,\"records\":9,\"lost\":0,\"ended\":true,\"meta\":{}}}\n".to_utf8()) == Unreadable("the recording does not state its integrity: line 1 is not a recording's header (Invalid JSON (recording: object)). ${advice}: {\"recording\":{\"version\":1,\"records\":9,\"lost\":0,\"ended\":true,\"meta\":{}}}")
expect Model.check_recording(config, "{\"seq\":1,\"op\":\"up\"}\n${whole}{\"seq\":2,\"op\":\"down\"}\n".to_utf8()) == Unreadable("the recording does not state its integrity: line 1 is not a recording's header (Missing field: recording). ${advice}: {\"seq\":1,\"op\":\"up\"}")

# Two recordings joined into one file are not one recording.
expect Model.check_recording(config, "${whole}{\"seq\":1,\"op\":\"up\"}\n${whole}{\"seq\":2,\"op\":\"down\"}\n".to_utf8()) == Unreadable("line 3: a second header line, and one file holds one recording: {\"recording\":{\"version\":1,\"records\":9,\"lost\":0,\"ended\":1,\"meta\":{\"detail\":\"default\",\"payloads\":\"full\"}}}")

# A header of a version this platform does not know is not guessed at.
expect Model.check_recording(config, "{\"recording\":{\"version\":2,\"records\":9,\"lost\":0,\"ended\":1,\"meta\":{}}}\n{\"seq\":1,\"op\":\"up\"}\n".to_utf8()) == Unreadable("the recording's header has version 2, and this platform reads version 1")

# Blank lines before the header are skipped and still counted.
expect Model.check_recording(config, "\n${whole}{\"seq\":1,\"op\":\"up\"}\n{\"seq\":2,\"op\":\"down\"}\n".to_utf8()).is_accepted()
expect Model.check_recording(config, "\n{\"seq\":1,\"op\":\"up\"}\n".to_utf8()) == Unreadable("the recording does not state its integrity: line 2 is not a recording's header (Missing field: recording). ${advice}: {\"seq\":1,\"op\":\"up\"}")

# A header may count its rows, and a file that holds another number was cut
# or changed after it was saved.
counting : U64, List(Str) -> List(U8)
counting = |count, ops| recording_under("{\"recording\":{\"version\":1,\"records\":9,\"lost\":0,\"ended\":1,\"rows\":${count.to_str()},\"meta\":{}}}\n", ops)

expect Model.check_recording(config, counting(2, ["up", "down"])).is_accepted()
expect Model.check_recording(config, counting(4, ["up", "down"])) == Unreadable("the header counts 4 rows and the file holds 2, so the file was cut or changed after it was saved")
expect Model.check_recording(config, counting(1, ["up", "down"])) == Unreadable("the header counts 1 row and the file holds 2, so the file was cut or changed after it was saved")
expect Model.check_recording(config, "{\"recording\":{\"version\":1,\"records\":9,\"lost\":0,\"ended\":1,\"rows\":\"two\",\"meta\":{}}}\n{\"seq\":1,\"op\":\"up\"}\n".to_utf8()) == Unreadable("line 1: the header's count of rows is not a count (Invalid JSON (recording: object)): {\"recording\":{\"version\":1,\"records\":9,\"lost\":0,\"ended\":1,\"rows\":\"two\",\"meta\":{}}}")

# ---------------------------------------------------------------------------
# What the machine needs of the recording's settings
# ---------------------------------------------------------------------------

## The counter's recording made at these settings.
made_at : Str -> List(U8)
made_at = |meta| recording_under(header({ records: "9", lost: 0, ended: 1, meta }), ["up", "down"])

needing : List((Str, List(Str))), Str -> Model.TraceVerdict(U64, [Up, Down])
needing = |needs, meta| Model.check_recording({ ..config, needs }, made_at(meta))

expect needing([("detail", ["debug"])], "\"detail\":\"debug\",\"payloads\":\"hashed\"").is_accepted()
expect needing([("detail", ["debug"])], "\"detail\":\"default\",\"payloads\":\"full\"") == Unreadable("the recording's detail is \"default\", and this machine needs \"debug\"")
expect needing([("detail", ["debug", "frames"])], "\"detail\":\"frames\"").is_accepted()
expect needing([("detail", ["debug", "frames"])], "\"detail\":\"default\"") == Unreadable("the recording's detail is \"default\", and this machine needs \"debug\" or \"frames\"")
expect needing([("detail", ["a", "b", "c"])], "\"detail\":\"d\"") == Unreadable("the recording's detail is \"d\", and this machine needs \"a\", \"b\" or \"c\"")

# Every entry must hold, and the first that does not is the one named.
expect needing([("detail", ["debug"]), ("payloads", ["full"])], "\"detail\":\"debug\",\"payloads\":\"full\"").is_accepted()
expect needing([("detail", ["debug"]), ("payloads", ["full"])], "\"detail\":\"debug\",\"payloads\":\"hashed\"") == Unreadable("the recording's payloads is \"hashed\", and this machine needs \"full\"")
expect needing([("detail", ["debug"]), ("payloads", ["full"])], "\"detail\":\"default\",\"payloads\":\"hashed\"") == Unreadable("the recording's detail is \"default\", and this machine needs \"debug\"")

# A recording that does not state a setting was not made at an accepted one.
expect needing([("detail", ["debug"])], "\"payloads\":\"full\"") == Unreadable("the recording does not state its detail, and this machine needs \"debug\"")
expect needing([("detail", ["debug"])], "") == Unreadable("the recording does not state its detail, and this machine needs \"debug\"")

# An entry that accepts no value accepts no recording.
expect needing([("detail", [])], "\"detail\":\"debug\"") == Unreadable("the recording's detail is \"debug\", and this machine accepts no value of it")

# The settings are checked before the rows are read and before `decode`.
expect Model.check_recording({ ..config, needs: [("detail", ["debug"])] }, "${whole}not a row\n".to_utf8()) == Unreadable("the recording's detail is \"default\", and this machine needs \"debug\"")

# `decode` is given the recording's settings by key.
by_setting : Model.TraceTarget(U64, [Up, Down], Op)
by_setting = {
	..config,
	decode: |{ meta, rows }| match (meta.get("host_os"), meta.len()) {
		(Ok("windows"), 2) => decode({ meta, rows })
		(Ok(other), count) => Err("the machine is for windows, and the run was on ${other}, of ${count.to_str()} settings")
		(Err(_), _) => Err("the recording does not say which system it ran on")
	},
}

expect Model.check_recording(by_setting, made_at("\"host_os\":\"windows\",\"detail\":\"default\"")).is_accepted()
expect Model.check_recording(by_setting, made_at("\"host_os\":\"linux\"")) == Unreadable("the machine is for windows, and the run was on linux, of 1 settings")
expect Model.check_recording(by_setting, made_at("")) == Unreadable("the recording does not say which system it ran on")

# A setting that is not a string is not a header this platform reads.
expect !Model.check_recording(config, made_at("\"detail\":3")).is_accepted()

# ---------------------------------------------------------------------------
# A recording with nothing to check is never accepted
# ---------------------------------------------------------------------------

# The counter's machine accepts no events at all, and a recording with none
# is still not accepted: it has a header and no rows.
expect Model.check_trace(counter, checks, []).is_accepted()
expect Model.check_recording(config, whole.to_utf8()) == Unreadable("the recording holds no rows, so the query selected nothing for the machine to check")
expect Model.check_recording(config, "${whole}\n\n".to_utf8()) == Unreadable("the recording holds no rows, so the query selected nothing for the machine to check")

# Nor is one whose rows `decode` makes no events of.
expect Model.check_recording({ ..config, decode: |_| Ok([]) }, recording(["up", "down"])) == Unreadable("`decode` made no events of 2 rows, and a run with no events breaks no rule")
expect Model.check_recording({ ..config, decode: |{ meta: _, rows }| Ok(rows.keep_if(|row| row.op == "up").map(|_| Up)) }, recording(["down"])) == Unreadable("`decode` made no events of 1 row, and a run with no events breaks no rule")

# What `decode` refuses is unreadable, for its reason.
expect Model.check_recording(config, recording(["up", "left", "down"])) == Unreadable("row 2: unknown op left")

# ---------------------------------------------------------------------------
# Reading a recording's rows
# ---------------------------------------------------------------------------

Row : { seq : U64, name : Str }

## The rows a recording holds under a whole header, as `decode` is given
## them, or the reason the recording is unreadable. The machine keeps every
## row it is given.
rows_in : List(U8) -> Try(List(row), Str)
	where [row.Json.Parseable([InvalidJson(Str)])]
rows_in = |bytes| {
	found = Model.check_recording(
		{
			name: "rows",
			machine: { init: [], enabled: |_| [], step: |kept, row| kept.append(row), rules: [] },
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

read : Str -> Try(List(Row), Str)
read = |text| rows_in("${whole}${text}".to_utf8())

expect read("{\"seq\":1,\"name\":\"a\"}\n{\"seq\":2,\"name\":\"b\"}\n") == Ok([{ seq: 1, name: "a" }, { seq: 2, name: "b" }])
expect read("{\"seq\":1,\"name\":\"run.start\"}\n{\"seq\":2}\n") == Err("line 3: Missing field: name: {\"seq\":2}")

# The last line need not end, keys the row does not name are skipped, and
# keys may come in any order.
expect read("{\"name\":\"a\",\"ts_ns\":7,\"payload\":{\"id\":[1,null]},\"seq\":1}") == Ok([{ seq: 1, name: "a" }])

# Blank lines are skipped and still counted, and Windows line ends are fine.
# The header is line 1.
expect read("{\"seq\":1,\"name\":\"a\"}\r\n\r\n  \r\n{\"seq\":2,\"name\":\"b\"}\r\n") == Ok([{ seq: 1, name: "a" }, { seq: 2, name: "b" }])
expect read("{\"seq\":1,\"name\":\"a\"}\n\nnot json\n") == Err("line 4: Invalid JSON: not json")
expect rows_in("${whole.trim_end()}\r\n{\"seq\":1,\"name\":\"a\"}\r\n".to_utf8()) == read("{\"seq\":1,\"name\":\"a\"}\n")

# What the parser says of a line cut short, a value of the wrong type, a
# number that does not fit, and rows held as one JSON array.
expect read("{\"seq\":1,\"name\":\"a\"}\n{\"seq\":2,\"na") == Err("line 3: unterminated string: {\"seq\":2,\"na")
expect read("{\"seq\":null,\"name\":\"a\"}") == Err("line 2: Invalid JSON (seq: null, name: string): {\"seq\":null,\"name\":\"a\"}")
expect read("{\"seq\":-1,\"name\":\"a\"}") == Err("line 2: Invalid JSON (seq: number, name: string): {\"seq\":-1,\"name\":\"a\"}")
expect read("[{\"seq\":1,\"name\":\"a\"}]") == Err("line 2: Invalid JSON: [{\"seq\":1,\"name\":\"a\"}]")

# The parser does not say which value has the wrong type, so the error lists
# what each key of the line holds: here a query flattened a payload key that
# is a number on the first row and a string on the second. Keys the row does
# not name are listed too, a nested value is named by its kind, and a comma,
# brace or quote inside a string is no separator.
Job : { seq : U64, id : U64 }

jobs : Str -> Try(List(Job), Str)
jobs = |text| rows_in("${whole}${text}".to_utf8())

expect jobs("{\"seq\":1,\"id\":7}\n{\"seq\":2,\"id\":\"7\"}\n") == Err("line 3: Invalid JSON (seq: number, id: string): {\"seq\":2,\"id\":\"7\"}")
expect jobs("{ \"seq\" : true , \"id\" : 1.5e3 }") == Err("line 2: Invalid JSON (seq: boolean, id: number): { \"seq\" : true , \"id\" : 1.5e3 }")
expect jobs("{\"note\":\"a, \\\"b\\\" }\",\"at\":[1,{\"x\":[2]}],\"in\":{\"k\":\"}\"},\"seq\":false,\"id\":null}") == Err("line 2: Invalid JSON (note: string, at: array, in: object, seq: boolean, id: null): {\"note\":\"a, \\\"b\\\" }\",\"at\":[1,{\"x\":[2]}],\"in\":{\"k\":\"}\"},\"seq\":false,\"id\":null}")

# Text that is not an object, or stops being one, gets the plain message or
# the keys read so far.
expect jobs("{}") == Err("line 2: Missing field: id: {}")
expect jobs("7") == Err("line 2: Invalid JSON: 7")
expect jobs("{\"seq\":1,\"id\":oops}") == Err("line 2: Invalid JSON (seq: number): {\"seq\":1,\"id\":oops}")
expect jobs("{\"seq\":\"1\" \"id\":2}") == Err("line 2: Invalid JSON (seq: string): {\"seq\":\"1\" \"id\":2}")

# Only the first sixteen keys are listed.
expect jobs("{${Str.join_with(List.repeat("\"id\":\"v\"", 17), ",")}}") == Err("line 2: Invalid JSON (${Str.join_with(List.repeat("id: string", 16), ", ")}): {${Str.join_with(List.repeat("\"id\":\"v\"", 17), ",")}}")

# Only the start of a long line is quoted.
expect read("{\"seq\":1,\"name\":7,\"pad\":\"${Str.repeat("x", 300)}\"}") == Err("line 2: Invalid JSON (seq: number, name: number, pad: string): {\"seq\":1,\"name\":7,\"pad\":\"${Str.repeat("x", 135)}...")

# Bytes that are not UTF-8 are an error, and not replaced.
expect rows_in(whole.to_utf8().concat([123, 34, 255, 34, 125])) == read_error("line 2: not UTF-8: {\"\u(fffd)\"}")

read_error : Str -> Try(List(Row), Str)
read_error = |problem| Err(problem)

# A UTF-8 byte-order mark before the header is skipped, and a UTF-16 file is
# named as one.
expect rows_in([0xEF, 0xBB, 0xBF].concat("${whole}{\"seq\":1,\"name\":\"a\"}\n".to_utf8())) == read("{\"seq\":1,\"name\":\"a\"}\n")
expect rows_in([0xFF, 0xFE, 123, 0, 34, 0]) == read_error("line 1: not UTF-8: the file starts with a UTF-16 byte-order mark")

# A column that may be NULL reads into a `Try`: `null` is `Err(Null)` and a
# value is `Ok`. A row without the key at all is still an error.
Nullable : { seq : U64, span : Try(U64, [Null]) }

spans : Str -> Try(List(Nullable), Str)
spans = |text| rows_in("${whole}${text}".to_utf8())

expect spans("{\"seq\":1,\"span\":null}\n{\"seq\":2,\"span\":1}\n") == Ok([{ seq: 1, span: Err(Null) }, { seq: 2, span: Ok(1) }])
expect spans("{\"seq\":1}\n") == Err("line 2: Missing field: span: {\"seq\":1}")
expect spans("{\"seq\":1,\"span\":\"one\"}\n") == Err("line 2: Invalid JSON (seq: number, span: string): {\"seq\":1,\"span\":\"one\"}")

# A JSON value held as text is parsed a second time, into any type that
# JSON parsing is derived for. Only the start of a long text is quoted.
expect action(" \"Checkout\" ") == Ok(Checkout)
expect action("") == Err("Invalid JSON: ")
expect action("null") == Err("Invalid JSON: null")
expect action("{\"Add\":{}}") == Err("Missing field: item: {\"Add\":{}}")
expect action("{\"Add\":{\"item\":7,\"pad\":\"${Str.repeat("x", 300)}\"}}") == Err("Invalid JSON (Add: object): {\"Add\":{\"item\":7,\"pad\":\"${Str.repeat("x", 136)}...")

sizes : Str -> Try(List(U64), Str)
sizes = |text| Model.json_text(text)

expect sizes("[1,2,3]") == Ok([1, 2, 3])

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

# `show` gives the verdict and then the decoded events beside their indexes.
# An accepted recording's line counts the goals it reached and names the
# others, so a run that reached none says so.
expect traced.show(recording(["up", "up", "up", "down", "down", "down"])) == "recording accepted: reached 1 of 1 goals\n6 events\n0: Up\n1: Up\n2: Up\n3: Down\n4: Down\n5: Down"
expect traced.show(recording(["up", "down"])) == "recording accepted: reached none of 1 goals; not reached: \"reaches three\"\n2 events\n0: Up\n1: Down"
expect Model.trace_target({ ..config, machine: loose, allows: anything.allows }).show(recording(["up", "up"])) == "recording accepted: reached 1 of 3 goals; not reached: \"reaches three\", \"comes down from three\"\n2 events\n0: Up\n1: Up"
expect Model.trace_target({ ..config, machine: { ..counter, rules: [] } }).show(recording(["up", "down"])) == "recording accepted: the machine has no goals\n2 events\n0: Up\n1: Down"

# A rejection is the line the target fails with, and the events follow.
expect traced.show(recording(["up", "down", "down"])) == "recording rejected: Refused({ at: 2, why: \"not among the events enabled here\" }) of 3 events; event 2: Down; state: 0\n3 events\n0: Up\n1: Down\n2: Down"
expect traced.show(recording(["up"])) == "recording rejected: Unfinished after 1 event; state: 1\n1 event\n0: Up"

# A recording the machine was not given is shown as the line the target
# fails with, and nothing else.
expect traced.show(under({ lost: 3, ended: 1 })) == "recording incomplete: lost 3 of 12 records"
expect traced.show(under({ lost: 0, ended: 0 })) == "recording incomplete: the run did not end"
expect traced.show(under({ lost: 1, ended: 0 })) == "recording incomplete: lost 1 of 10 records, and the run did not end"
expect traced.show(recording_under(header({ records: "null", lost: 1, ended: 1, meta: "" }), ["up"])) == "recording incomplete: lost 1 record"
expect pinned.show(made_at("\"detail\":\"debug\"")) == "recording unreadable: the recording's detail is \"debug\", and this machine needs \"default\""
expect traced.show(recording(["up", "left"])) == "recording unreadable: row 2: unknown op left"
expect traced.show("${whole}{\"seq\":1,\"op\":\"up\"}\n{\"seq\":2,\"op".to_utf8()) == "recording unreadable: line 3: unterminated string: {\"seq\":2,\"op"
expect traced.show("{\"seq\":1,\"op\":\"up\"}\n".to_utf8()) == "recording unreadable: the recording does not state its integrity: line 1 is not a recording's header (Missing field: recording). ${advice}: {\"seq\":1,\"op\":\"up\"}"
