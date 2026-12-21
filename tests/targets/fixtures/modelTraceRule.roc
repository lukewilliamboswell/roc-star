app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz
import star.Model

# A trace target on a counter that goes past its limit when its recording
# says so. The declared example is a run that breaks no rule and reaches
# every goal, so `check` passes; the seed records four `up`s, which break
# "never above three", so its replay is a finding. Bytes a fuzzer makes are
# no recording at all, so every campaign is a finding too. `show` prints the
# seed's rows and events.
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

## One row for each event.
Row : { seq : U64, op : Str }

decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List([Up, Down, End]), Str)
decode = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| match row.op {
		"up" => Ok(Up)
		"down" => Ok(Down)
		"end" => Ok(End)
		other => Err("unknown op ${other}")
	},
)

config : Model.TraceTarget(State, [Up, Down, End], Row)
config = {
	name: "model-trace-rule",
	machine: counter,
	needs: [("detail", ["default"])],
	decode,
	allows: |state, _| if (state.ended) Err("the run has ended") else Ok({}),
	finished: |state| state.ended,
	examples: [Fuzz.saved({ name: "up to three and down", revision: "1", bytes: recording(["up", "up", "up", "down", "end"]) })],
}

## A recording as `TARGET validate` saves one: a line that says what the
## recording states of itself, then a line for each op. A suite has no need
## to write one.
saved : { lost : U64, ended : U64, detail : Str }, List(Str) -> List(U8)
saved = |{ lost, ended, detail }, ops| {
	var $lines = ["{\"recording\":{\"version\":1,\"records\":${ops.len().to_str()},\"lost\":${lost.to_str()},\"ended\":${ended.to_str()},\"rows\":${ops.len().to_str()},\"meta\":{\"detail\":\"${detail}\"}}}\n"]
	for op in ops {
		$lines = $lines.append("{\"seq\":${$lines.len().to_str()},\"op\":\"${op}\"}\n")
	}
	Str.join_with($lines, "").to_utf8()
}

recording : List(Str) -> List(U8)
recording = |ops| saved({ lost: 0, ended: 1, detail: "default" }, ops)

target = Model.trace_target(config)

## The seed in `tests/targets.json`: four `up`s and the end row.
seed : List(U8)
seed = recording(["up", "up", "up", "up", "end"])

## Target show gives the verdict, what the recording states, its rows and
## its events.
expect target.show(seed) == "recording rejected: Violated({ rule: \"never above three\", at: 3 }) of 5 events; event 3: Up; before: { count: 3, ended: False }; after: { count: 4, ended: False }\nstates: version 1, 5 records, 0 lost, the run ended\nmeta: detail: \"default\"\n5 rows\n1: seq: INTEGER 1, op: TEXT \"up\"\n2: seq: INTEGER 2, op: TEXT \"up\"\n3: seq: INTEGER 3, op: TEXT \"up\"\n4: seq: INTEGER 4, op: TEXT \"up\"\n5: seq: INTEGER 5, op: TEXT \"end\"\n5 events\n0: Up\n1: Up\n2: Up\n3: Up\n4: End"

## The fourth `up` breaks the counter's upper-bound rule.
expect Model.check_recording(config, seed) == Violated({ rule: "never above three", at: 3, event: Up, before: { count: 3, ended: Bool.False }, after: { count: 4, ended: Bool.False } })

## The declared example is accepted and reaches every goal.
expect Model.check_recording(config, target.example(0).bytes) == Accepted({ state: { count: 2, ended: Bool.True }, reached: Model.goals(counter), unreached: [] })

## A recording whose rows stop before the end row is unfinished, and one
## that says its run did not end is incomplete whatever its rows hold.
expect Model.check_recording(config, recording(["up", "down"])) == Unfinished({ state: { count: 0, ended: Bool.False } })
expect Model.check_recording(config, saved({ lost: 0, ended: 0, detail: "default" }, ["up", "up", "up", "down", "end"])) == Incomplete({ lost: 0, ended: Bool.False })
expect Model.check_recording(config, saved({ lost: 2, ended: 1, detail: "default" }, ["up", "up", "up", "down", "end"])) == Incomplete({ lost: 2, ended: Bool.True })

## A recording made at another setting, one with no rows and bytes that are
## no recording are unreadable.
expect Model.check_recording(config, saved({ lost: 0, ended: 1, detail: "debug" }, ["up", "up", "up", "down", "end"])) == Unreadable("the recording's detail is \"debug\", and this machine needs \"default\"")
expect Model.check_recording(config, recording([])) == Unreadable("the recording holds no rows, so the query selected nothing for the machine to check")
expect !Model.check_recording(config, [0, 0, 0, 0]).is_accepted()
expect !Model.check_recording(config, "{\"seq\":1,\"op\":\"up\"}\n{\"seq\":2,\"op\":\"end\"}\n".to_utf8()).is_accepted()

## Nothing may follow the end row.
expect Model.check_recording(config, recording(["end", "up"])) == Refused({ at: 1, event: Up, state: { count: 0, ended: Bool.True }, why: "the run has ended" })

## The small world holds its rules, so a rule a recording breaks is news.
expect Model.check(counter, { depth: 10 }).verdict == Holds(Exhausted)
