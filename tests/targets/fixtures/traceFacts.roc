app [target] { star: platform "../../../platform/main.roc" }

# Trace targets for `scripts/test_models.roc`, which gives them queries over
# `examples/cartTrace/capture.sqlite`: 28 records, of which 18 begin or end
# one of nine turns.

import star.Model
import star.Star

Event : [Begin, End]

Row : { seq : U64, phase : Str }

## The state is how many turns are open: a turn never begins inside another.
turns : Model.Machine(U64, Event)
turns = {
	init: 0,
	enabled: |open| if (open == 0) [Begin] else [End],
	step: |open, event| match event {
		Begin => open + 1
		End => if (open == 0) 0 else open - 1
	},
	rules: [
		Model.always("one turn at a time", |open| open <= 1),
		Model.step_sometimes("a turn ends", |{ before: _, event, after: _ }| event == End),
	],
}

decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Event), Str)
decode = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| match row.phase {
		"begin" => Ok(Begin)
		"end" => Ok(End)
		other => Err("unknown phase ${other}")
	},
)

target = Star.suite([
	Model.trace_target({
		name: "turns",
		machine: turns,
		needs: [],
		decode,
		allows: |_, _| Ok({}),
		finished: |_| Bool.True,
	}),
	Model.trace_target_from_snapshot({
		name: "turns-from-row-1",
		machine: turns,
		needs: [],
		sync_from_snapshot: |row| if (row.phase == "begin") Ok(1) else Ok(0),
		decode,
		allows: |_, _| Ok({}),
		finished: |_| Bool.True,
		examples: [],
	}),
])
