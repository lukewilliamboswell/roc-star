app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz
import star.Model

# A trace target on a counter that goes past its limit when its recording
# says so. The declared example is a run that breaks no rule and reaches
# every goal, so `check` passes; the seed records four `up`s, which break
# "never above three", so its replay is a finding. Bytes a fuzzer makes are
# no recording at all, so every campaign is a finding too. `show` lists the
# seed's events without running them.
State : { count : U64, ended : Bool }

counter : Model.Machine(State, [Up, Down, End])
counter = {
	init: { count: 0, ended: Bool.False },
	enabled: |state| if (state.ended) [] else if (state.count == 0) [Up, End] else if (state.count == 3) [Down, End] else [Up, Down, End],
	step: |state, event| match event {
		Up => { ..state, count: state.count + 1 }
		Down => { ..state, count: if (state.count == 0) 0 else state.count - 1 }
		End => { ..state, ended: Bool.True }
	},
	rules: [
		Model.always("never above three", |state| state.count <= 3),
		Model.sometimes("reaches three", |state| state.count == 3),
		Model.step_sometimes("comes down from three", |{ before, event, after: _ }| event == Down and before.count == 3),
	],
}

## One row for each event, as `{"seq":1,"op":"up"}`.
decode : List(U8) -> Try(List([Up, Down, End]), Str)
decode = |bytes| {
	rows : List({ seq : U64, op : Str })
	rows = Model.json_lines(bytes)?
	Model.in_sequence(rows, |row| row.seq)?
	rows.map_try(
		|row| match row.op {
			"up" => Ok(Up)
			"down" => Ok(Down)
			"end" => Ok(End)
			other => Err("row ${row.seq.to_str()}: unknown op ${other}")
		},
	)
}

checks = {
	allows: |state, _| if (state.ended) Err("the run has ended") else Ok({}),
	finished: |state| state.ended,
}

recording : List(Str) -> List(U8)
recording = |ops| {
	var $lines = []
	for op in ops {
		$lines = $lines.append("{\"seq\":${($lines.len() + 1).to_str()},\"op\":\"${op}\"}\n")
	}
	Str.join_with($lines, "").to_utf8()
}

target = Model.trace_target({
	name: "model-trace-rule",
	machine: counter,
	decode,
	allows: checks.allows,
	finished: checks.finished,
	examples: [Fuzz.saved({ name: "up to three and down", revision: "1", bytes: recording(["up", "up", "up", "down", "end"]) })],
})

## The seed in `tests/targets.json`: four `up`s and the end row.
seed : List(U8)
seed = recording(["up", "up", "up", "up", "end"])

## Target show lists the decoded events without running the machine.
expect target.show(seed) == "5 events\n0: Up\n1: Up\n2: Up\n3: Up\n4: End"

## The fourth `up` breaks the counter's upper-bound rule.
expect Model.check_trace(counter, checks, decode(seed) ?? []) == Violated({ rule: "never above three", at: 3, event: Up, before: { count: 3, ended: Bool.False }, after: { count: 4, ended: Bool.False } })

## The declared example is accepted and reaches every goal.
expect Model.check_trace(counter, checks, decode(target.example(0).bytes) ?? []) == Accepted({ state: { count: 2, ended: Bool.True }, reached: Model.goals(counter), unreached: [] })

## A recording without its end row is unfinished, and no rows at all is one.
expect Model.check_trace(counter, checks, decode(recording(["up", "down"])) ?? [End]) == Unfinished({ state: { count: 0, ended: Bool.False } })
expect Model.check_trace(counter, checks, decode([]) ?? [End]) == Unfinished({ state: { count: 0, ended: Bool.False } })

## Nothing may follow the end row.
expect Model.check_trace(counter, checks, decode(recording(["end", "up"])) ?? []) == Refused({ at: 1, event: Up, state: { count: 0, ended: Bool.True }, why: "the run has ended" })

## The small world holds its rules, so a rule a recording breaks is news.
expect Model.check(counter, { depth: 10 }).verdict == Holds(Exhausted)
