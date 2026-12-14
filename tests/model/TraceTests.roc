import star.Fuzz
import star.Model

## Tests of checking a recorded run: `Model.check_trace`, the helpers that
## read a recording, and the parts of a `Model.trace_target` that need no
## host. Running a recording through a target is tested by the fixture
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

Row : { seq : U64, name : Str }

rows : Try(List(Row), Str)
rows = Model.json_lines("{\"seq\":1,\"name\":\"run.start\"}\n{\"seq\":2}\n".to_utf8())

expect rows == Err("line 2: Missing field: name: {\"seq\":2}")

Action : [Add({ item : Str }), Checkout]

action : Str -> Try(Action, Str)
action = |payload| Model.json_text(payload)

expect action("{\"Add\":{\"item\":\"tea\"}}") == Ok(Add({ item: "tea" }))
expect action("\"Checkout\"") == Ok(Checkout)
expect action("{\"Discount\":50}") == Err("Invalid JSON (Discount: number): {\"Discount\":50}")

expect Model.in_sequence([{ seq: 7 }, { seq: 8 }], |row| row.seq) == Ok({})
expect Model.in_sequence([{ seq: 7 }, { seq: 9 }], |row| row.seq) == Err("sequence number 9 follows 7 where 8 was due")

expect Model.none_lost([{ seq: 4, lost: 0 }, { seq: 9, lost: 0 }], |row| row.lost) == Ok({})
expect Model.none_lost([{ seq: 4, lost: 2 }, { seq: 9, lost: 2 }], |row| row.lost) == Err("the recording lost 2 records")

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
}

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
# Reading a recording
# ---------------------------------------------------------------------------

read : Str -> Try(List(Row), Str)
read = |text| Model.json_lines(text.to_utf8())

expect read("{\"seq\":1,\"name\":\"a\"}\n{\"seq\":2,\"name\":\"b\"}\n") == Ok([{ seq: 1, name: "a" }, { seq: 2, name: "b" }])

# The last line need not end, keys the row does not name are skipped, and
# keys may come in any order.
expect read("{\"name\":\"a\",\"ts_ns\":7,\"payload\":{\"id\":[1,null]},\"seq\":1}") == Ok([{ seq: 1, name: "a" }])

# No lines at all is no rows, and not an error: `finished` rejects the run.
expect read("") == Ok([])
expect read("\n\n") == Ok([])

# Blank lines are skipped and still counted, and Windows line ends are fine.
expect read("{\"seq\":1,\"name\":\"a\"}\r\n\r\n  \r\n{\"seq\":2,\"name\":\"b\"}\r\n") == Ok([{ seq: 1, name: "a" }, { seq: 2, name: "b" }])
expect read("{\"seq\":1,\"name\":\"a\"}\n\nnot json\n") == Err("line 3: Invalid JSON: not json")

# What the parser says of a line cut short, a value of the wrong type, a
# number that does not fit, and a file that is one JSON array.
expect read("{\"seq\":1,\"name\":\"a\"}\n{\"seq\":2,\"na") == Err("line 2: unterminated string: {\"seq\":2,\"na")
expect read("{\"seq\":null,\"name\":\"a\"}") == Err("line 1: Invalid JSON (seq: null, name: string): {\"seq\":null,\"name\":\"a\"}")
expect read("{\"seq\":-1,\"name\":\"a\"}") == Err("line 1: Invalid JSON (seq: number, name: string): {\"seq\":-1,\"name\":\"a\"}")
expect read("[{\"seq\":1,\"name\":\"a\"}]") == Err("line 1: Invalid JSON: [{\"seq\":1,\"name\":\"a\"}]")

# The parser does not say which value has the wrong type, so the error lists
# what each key of the line holds: here a query flattened a payload key that
# is a number on the first row and a string on the second. Keys the row does
# not name are listed too, a nested value is named by its kind, and a comma,
# brace or quote inside a string is no separator.
Job : { seq : U64, id : U64 }

jobs : Str -> Try(List(Job), Str)
jobs = |text| Model.json_lines(text.to_utf8())

expect jobs("{\"seq\":1,\"id\":7}\n{\"seq\":2,\"id\":\"7\"}\n") == Err("line 2: Invalid JSON (seq: number, id: string): {\"seq\":2,\"id\":\"7\"}")
expect jobs("{ \"seq\" : true , \"id\" : 1.5e3 }") == Err("line 1: Invalid JSON (seq: boolean, id: number): { \"seq\" : true , \"id\" : 1.5e3 }")
expect jobs("{\"note\":\"a, \\\"b\\\" }\",\"at\":[1,{\"x\":[2]}],\"in\":{\"k\":\"}\"},\"seq\":false,\"id\":null}") == Err("line 1: Invalid JSON (note: string, at: array, in: object, seq: boolean, id: null): {\"note\":\"a, \\\"b\\\" }\",\"at\":[1,{\"x\":[2]}],\"in\":{\"k\":\"}\"},\"seq\":false,\"id\":null}")

# Text that is not an object, or stops being one, gets the plain message or
# the keys read so far.
expect jobs("{}") == Err("line 1: Missing field: id: {}")
expect jobs("7") == Err("line 1: Invalid JSON: 7")
expect jobs("{\"seq\":1,\"id\":oops}") == Err("line 1: Invalid JSON (seq: number): {\"seq\":1,\"id\":oops}")
expect jobs("{\"seq\":\"1\" \"id\":2}") == Err("line 1: Invalid JSON (seq: string): {\"seq\":\"1\" \"id\":2}")

# Only the first sixteen keys are listed.
expect jobs("{${Str.join_with(List.repeat("\"id\":\"v\"", 17), ",")}}") == Err("line 1: Invalid JSON (${Str.join_with(List.repeat("id: string", 16), ", ")}): {${Str.join_with(List.repeat("\"id\":\"v\"", 17), ",")}}")

# Only the start of a long line is quoted.
expect read("{\"seq\":1,\"name\":7,\"pad\":\"${Str.repeat("x", 300)}\"}") == Err("line 1: Invalid JSON (seq: number, name: number, pad: string): {\"seq\":1,\"name\":7,\"pad\":\"${Str.repeat("x", 135)}...")

# Bytes that are not UTF-8 are an error, and not replaced.
expect Model.json_lines([123, 34, 255, 34, 125]) == read_error("line 1: not UTF-8: {\"\u(fffd)\"}")

read_error : Str -> Try(List(Row), Str)
read_error = |problem| Err(problem)

# A UTF-8 byte-order mark is skipped, and a UTF-16 file is named as one.
expect Model.json_lines([0xEF, 0xBB, 0xBF].concat("{\"seq\":1,\"name\":\"a\"}\n".to_utf8())) == read("{\"seq\":1,\"name\":\"a\"}\n")
expect Model.json_lines([0xFF, 0xFE, 123, 0, 34, 0]) == read_error("line 1: not UTF-8: the file starts with a UTF-16 byte-order mark")

# A column that may be NULL reads into a `Try`: `null` is `Err(Null)` and a
# value is `Ok`. A row without the key at all is still an error.
Nullable : { seq : U64, span : Try(U64, [Null]) }

spans : Str -> Try(List(Nullable), Str)
spans = |text| Model.json_lines(text.to_utf8())

expect spans("{\"seq\":1,\"span\":null}\n{\"seq\":2,\"span\":1}\n") == Ok([{ seq: 1, span: Err(Null) }, { seq: 2, span: Ok(1) }])
expect spans("{\"seq\":1}\n") == Err("line 1: Missing field: span: {\"seq\":1}")
expect spans("{\"seq\":1,\"span\":\"one\"}\n") == Err("line 1: Invalid JSON (seq: number, span: string): {\"seq\":1,\"span\":\"one\"}")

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

numbers : List(U64) -> Try({}, Str)
numbers = |found| Model.in_sequence(found, |number| number)

expect numbers([]) == Ok({})
expect numbers([41]) == Ok({})
expect numbers([1, 2, 3, 4]) == Ok({})
expect numbers([0, 1, 2]) == Ok({})
expect numbers([1, 2, 4, 5, 7]) == Err("sequence number 4 follows 2 where 3 was due")
expect numbers([1, 2, 2]) == Err("sequence number 2 follows 2 where 3 was due")
expect numbers([3, 2]) == Err("sequence number 2 follows 3 where 4 was due")
expect numbers([5, 0]) == Err("sequence number 0 follows 5 where 6 was due")
expect numbers([U64.highest, 0]) == Err("sequence number 0 follows 18446744073709551615 where no higher number was due")

# Rows a query has filtered have gaps, and carry instead a count of the
# records the whole recording lost. Every row holds the same count, and the
# first one that is not zero is the error.
lost : List(U64) -> Try({}, Str)
lost = |counts| Model.none_lost(counts, |count| count)

expect lost([]) == Ok({})
expect lost([0, 0, 0]) == Ok({})
expect lost([1, 1]) == Err("the recording lost 1 record")
expect lost([0, 3, 5]) == Err("the recording lost 3 records")
expect Model.in_sequence([{ seq: 2, lost: 0 }, { seq: 5, lost: 0 }], |row| row.seq).is_err()
expect Model.none_lost([{ seq: 2, lost: 0 }, { seq: 5, lost: 0 }], |row| row.lost) == Ok({})

# ---------------------------------------------------------------------------
# A recording as a target's input
# ---------------------------------------------------------------------------

## Rows of a counter's run: `{"seq":1,"op":"up"}`, ending with `"op":"end"`.
## The decoder drops the end row once it has seen it, and refuses a file
## without one.
decode : List(U8) -> Try(List([Up, Down]), Str)
decode = |bytes| {
	found : List({ seq : U64, op : Str })
	found = Model.json_lines(bytes)?
	Model.in_sequence(found, |row| row.seq)?
	match found.last() {
		Ok({ seq: _, op: "end" }) => found.drop_last(1).map_try(
			|row| match row.op {
				"up" => Ok(Up)
				"down" => Ok(Down)
				other => Err("row ${row.seq.to_str()}: unknown op ${other}")
			},
		)
		_ => Err("the recording has no end row")
	}
}

recording : List(Str) -> List(U8)
recording = |ops| {
	var $lines = []
	for op in ops {
		$lines = $lines.append("{\"seq\":${($lines.len() + 1).to_str()},\"op\":\"${op}\"}\n")
	}
	Str.join_with($lines, "").to_utf8()
}

expect decode(recording(["up", "down", "end"])) == Ok([Up, Down])
expect decode(recording(["up", "down"])) == Err("the recording has no end row")
expect decode(recording(["up", "left", "end"])) == Err("row 2: unknown op left")
expect decode([]) == Err("the recording has no end row")

traced = Model.trace_target({ name: "counter trace", machine: counter, decode, allows: checks.allows, finished: checks.finished })

pinned = Model.trace_target({
	name: "counter trace with a run",
	machine: counter,
	decode,
	allows: checks.allows,
	finished: checks.finished,
	examples: [Fuzz.saved({ name: "up to three and back", revision: "1", bytes: recording(["up", "up", "up", "down", "down", "down", "end"]) })],
})

# The target is named, declares the machine's goals, and has the examples it
# was given: none unless some are declared.
expect traced.name() == "counter trace"
expect traced.goals() == ["reaches three"]
expect traced.example_count() == 0
expect pinned.example_count() == 1
expect pinned.example(0).name == "up to three and back"
expect decode(pinned.example(0).bytes).map_ok(|events| Model.check_trace(counter, checks, events).is_accepted()) == Ok(Bool.True)

# `show` lists the decoded events beside their indexes and runs nothing: the
# second `down` here would crash the counter's `step`.
expect traced.show(recording(["up", "down", "down", "end"])) == "3 events\n0: Up\n1: Down\n2: Down"
expect traced.show(recording(["end"])) == "0 events"

# A recording it cannot read is shown as that, with the decoder's reason.
expect traced.show(recording(["up", "down"])) == "recording unreadable: the recording has no end row"
expect traced.show("{\"seq\":1,\"op\":\"up\"}\n{\"seq\":3,\"op\":\"end\"}\n".to_utf8()) == "recording unreadable: sequence number 3 follows 1 where 2 was due"
expect traced.show("{\"seq\":1,\"op\":\"up\"}\n{\"seq\":2,\"op".to_utf8()) == "recording unreadable: line 2: unterminated string: {\"seq\":2,\"op"
