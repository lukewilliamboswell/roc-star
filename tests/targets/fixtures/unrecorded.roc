app [target] { star: platform "../../../platform/main.roc" }

import star.Bench
import star.Fuzz
import star.Model
import star.Star

# One target with a recorded input among targets that have none. A check of
# those has judged nothing, so it neither passes nor fails. The script
# scripts/test_targets.roc runs each alone and all of them as a suite.

accept : List(U8) -> U8
accept = |_| 0

counter : Model.Machine(U64, [Up])
counter = {
	init: 0,
	enabled: |_| [Up],
	step: |state, _| state + 1,
	rules: [Model.always("counts", |state| state < 100)],
}

decode : { meta : Dict(Str, Str), rows : List({ seq : U64 }) } -> Try(List([Up]), Str)
decode = |{ meta: _, rows }| Model.map_rows(rows, |_| Ok(Up))

## Its mutants have no example, so in a build without `--fuzz` nothing runs them.
faults = Fuzz.mutants_target({
	name: "faults",
	baseline: Fuzz.from_bytes({ name: "without a fault", examples: [], test: accept }),
	mutants: [{ name: "one", target: Fuzz.from_bytes({ name: "with a fault", examples: [], test: |_| 1 }) }],
})

target = Star.suite([
	Fuzz.from_bytes({ name: "recorded", examples: [Fuzz.saved({ name: "one", revision: "1", bytes: [1] })], test: accept }),
	Fuzz.from_bytes({ name: "unrecorded", examples: [], test: accept }),
	faults,
	Model.trace_target({
		name: "recording",
		machine: counter,
		needs: [],
		decode,
		allows: |_, _| Ok({}),
		finished: |_| True,
		examples: [],
	}),
	Bench.workload({ name: "sort", cases: [16.U64, 32], setup: |n| List.repeat(1.U64, n), run: |values| values.len() }),
])
