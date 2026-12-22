import Binary
import Fuzz
import Model
import Target

## Benchmark workloads: code run on purpose-built inputs to measure what it
## costs, not to search for failures.
##
## A workload is a value of the same `Target` type as a fuzz target, so it
## lives in the same app file and joins the same `Star.suite`:
##
## ```roc
## target = Star.suite([
## 	parse_round_trip,
## 	Bench.workload({
## 		name: "scan escapes",
## 		cases: [1024, 2048, 4096, 8192, 16384],
## 		setup: |n| escapes(n),
## 		run: |doc| scan(doc),
## 		max_growth: Linear,
## 	}),
## 	Bench.scenario({ name: "parse config", setup: || sample_config, run: |text| parse(text) }),
## ])
## ```
##
## `TARGET bench` runs every workload of the executable (or the ones named on
## the command line). For each case it calls `setup` and then `run` many
## times, measuring only `run`: time, allocations, and retired instructions
## and cycles when hardware counters are available. It then records CPU and
## allocation profiles for the same case. A workload with several cases
## reports how each cost and each function grows across them. Build without
## `--fuzz` (`roc build --debug`) for undistorted numbers. `check`, `explore`
## and the other correctness commands skip workloads.
##
## Every run builds a fresh input with `setup`, which is not measured, and
## hands it to the runner, which passes it on to `run`. The compiler cannot
## see through that hand-over, so a `run` whose input it could compute while
## building is still measured running. The runner holds the input and the
## result of `run` until the measurement has stopped and releases them after
## it, so releasing them is not counted, and the work that produces the
## result cannot be optimized away. Because the runner holds the input, `run`
## shares it, and a `run` that updates its input in place copies it first:
## use [`in_place`](#Bench.in_place) when updating the input is the
## operation.
Bench := [].{

	## The settings of a workload; see [`workload`](#Bench.workload). Only
	## `name`, `cases`, `setup` and `run` are required.
	Workload(case, input, output) := {
		name : Str,
		cases : List(case),
		setup : case -> input,
		run : input -> output,
		measure : Bench.Measure(input, output) ?? Case,
		max_growth : Target.Growth ?? Unlimited,
	}

	## The settings of an effectful workload; see [`workload!`](#Bench.workload!).
	EffectfulWorkload(case, input, output) := {
		name : Str,
		cases : List(case),
		setup! : case => input,
		run! : input => output,
		measure : Bench.Measure(input, output) ?? Case,
		max_growth : Target.Growth ?? Unlimited,
	}

	## The settings of a workload that updates its input in place; see
	## [`in_place`](#Bench.in_place).
	InPlace(case, input) := {
		name : Str,
		cases : List(case),
		setup : case -> input,
		update : input -> input,
		measure : Bench.Measure(input, input) ?? Case,
		max_growth : Target.Growth ?? Unlimited,
	}

	## The settings of an effectful in-place workload; see
	## [`in_place!`](#Bench.in_place!).
	EffectfulInPlace(case, input) := {
		name : Str,
		cases : List(case),
		setup! : case => input,
		update! : input => input,
		measure : Bench.Measure(input, input) ?? Case,
		max_growth : Target.Growth ?? Unlimited,
	}

	## What a workload's growth is fitted against: the parameters of its
	## cases (`Case`, the default), or sizes read from each case's input
	## ([`input`](#Bench.input)) or from the result of `run`
	## ([`output`](#Bench.output)).
	Measure(input, output) := [Case, Input(input -> List(U8)), Output(output -> List(U8))]

	## Fit the growth against sizes read from each case's input: a number,
	## or a record of numbers for several sizes, each fitted on its own.
	##
	## ```roc
	## measure: Bench.input(|graph| { nodes: graph.nodes.len(), edges: graph.edges.len() }),
	## ```
	##
	## The function runs outside the measurement, once per case.
	input : (input -> size) -> Bench.Measure(input, output) where [size.Fuzz.Encodable]
	input = |size| Input(|value| Binary.encode(size(value)))

	## Fit the growth against sizes read from the result of `run`, such as
	## the size of the output when the work follows it:
	##
	## ```roc
	## measure: Bench.output(|layout| layout.virtual_nodes),
	## ```
	##
	## The function runs outside the measurement, once per case.
	output : (output -> size) -> Bench.Measure(input, output) where [size.Fuzz.Encodable]
	output = |size| Output(|value| Binary.encode(size(value)))

	## A workload measured at each of `cases`. `setup` builds the input for
	## one case; `run` is the code being measured.
	##
	## A case is a number or a record, its parameters. A number is the size
	## of the case: `cases: [512, 1024, 2048, 4096, 8192]` with `setup: |n| ...`.
	## A record names each parameter: `cases: [{ nodes: 100, density: 2 },
	## ...]` with `setup: |c| graph(c.nodes, c.density)`. A parameter that
	## is a `Str`, `Bool` or tag labels the case without being a size. Growth
	## is fitted against each number that varies across the cases, so give
	## one at least five values, each double the last. A growth takes at
	## least four, the largest at least four times the smallest, and a
	## limit on time takes five.
	## A field named `seed` is not a parameter: cases that differ only in
	## their seed are instances of one case, measured separately and
	## reported together with their spread (see [`seeded`](#Bench.seeded)).
	##
	## Two settings are optional:
	##
	## - `measure` fits the growth against sizes read from the input or the
	##   result instead of the case's parameters; see [`input`](#Bench.input)
	##   and [`output`](#Bench.output).
	## - `max_growth` is the fastest the cost (retired instructions, else
	##   time) may grow: `Constant`, `Logarithmic`, `Linear`, `NLogN`,
	##   `Quadratic`, `Cubic`, `Power(k)` for n^k, or `Exponential`. It is a
	##   ceiling: a cost that grows more slowly passes, and one that grows
	##   clearly faster is a finding, and `bench` exits with status 1. When
	##   the measurements do not settle it, `bench` reports the limit as not
	##   judged. With too few sizes to measure a growth, the limit can never
	##   be checked: `bench` says which sizes to try and exits with status 1.
	workload : Bench.Workload(case, input, output) -> Target
		where [case.Fuzz.Encodable, case.Fuzz.Parseable(errs)]
	workload = |config| {
		setup = config.setup
		run = config.run
		measure = config.measure
		cases(config.name, config.cases, config.max_growth, kind_of(measure), |case| shared!(setup(case), measure, |value| run(value)))
	}

	## Effectful sibling of [`workload`](#Bench.workload).
	workload! : Bench.EffectfulWorkload(case, input, output) -> Target
		where [case.Fuzz.Encodable, case.Fuzz.Parseable(errs)]
	workload! = |config| {
		setup! = config.setup!
		run! = config.run!
		measure = config.measure
		cases(config.name, config.cases, config.max_growth, kind_of(measure), |case| shared!(setup!(case), measure, run!))
	}

	## A workload whose point is updating its input in place, such as
	## inserting into a prefilled structure. `update` owns its input, so an
	## update in place does not copy it, and returns the updated value, which
	## the runner releases after the measurement. The other settings are
	## those of [`workload`](#Bench.workload); [`output`](#Bench.output) reads
	## the updated value.
	in_place : Bench.InPlace(case, input) -> Target
		where [case.Fuzz.Encodable, case.Fuzz.Parseable(errs)]
	in_place = |config| {
		setup = config.setup
		update = config.update
		measure = config.measure
		cases(config.name, config.cases, config.max_growth, kind_of(measure), |case| owned!(setup(case), measure, |value| update(value)))
	}

	## Effectful sibling of [`in_place`](#Bench.in_place).
	in_place! : Bench.EffectfulInPlace(case, input) -> Target
		where [case.Fuzz.Encodable, case.Fuzz.Parseable(errs)]
	in_place! = |config| {
		setup! = config.setup!
		update! = config.update!
		measure = config.measure
		cases(config.name, config.cases, config.max_growth, kind_of(measure), |case| owned!(setup!(case), measure, update!))
	}

	## Settings for [`from_model`](#Bench.from_model).
	FromModelSpec(state, event, case, sut) := {
		name : Str,
		machine : Model.Machine(state, event),
		cases : List(case),
		plan : case -> { setup : List(event), timed : List(event) },
		require_goals : List(Str) ?? [],
		mode : [Replay, Apply] ?? Replay,
		sut_init : sut,
		sut_step : sut, event -> sut,
		finish : sut -> U64,
		max_growth : Target.Growth ?? Unlimited,
	}

	## Build a workload from a `Model.Machine` trace plan.
	##
	## Validation (`Model.replay` or `Model.apply`), `require_goals` checks,
	## and folding `setup` over `sut_init` all run strictly outside
	## `Bench.start!()` / `Bench.stop!()`. Because `Bench.workload` executes
	## `setup` on every sample, keep `cases` modest or use a lightweight model
	## when validating inside `setup`. Only folding `timed` over the
	## prepared SUT state and calling `finish` are measured.
	##
	## Note: `from_model` delegates to `Bench.workload` (`shared!`), so `sut`
	## is shared during the timed fold rather than uniquely owned.
	from_model : Bench.FromModelSpec(state, event, case, sut) -> Target
		where [case.Fuzz.Encodable, case.Fuzz.Parseable(errs), state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	from_model = |config| {
		name = config.name
		machine = config.machine
		plan = config.plan
		require_goals = config.require_goals
		mode = config.mode
		sut_init = config.sut_init
		sut_step = config.sut_step
		finish = config.finish
		Bench.workload({
			name,
			cases: config.cases,
			max_growth: config.max_growth,
			setup: |case| {
				planned = plan(case)
				if planned.timed.is_empty() {
					crash "Bench.from_model (${name}): plan produced an empty timed event list"
				}
				full = planned.setup.concat(planned.timed)
				reached = match mode {
					Replay => {
						replayed = Model.replay(machine, full)
						match replayed.verdict {
							Completed => replayed.reached
							other => crash "Bench.from_model (${name}): replay failed: ${Str.inspect(other)}"
						}
					}
					Apply => {
						applied = Model.apply(machine, full)
						match applied.verdict {
							Completed => applied.reached
							other => crash "Bench.from_model (${name}): apply failed: ${Str.inspect(other)}"
						}
					}
				}
				for goal in require_goals {
					if !reached.contains(goal) {
						crash "Bench.from_model (${name}): required goal \"${goal}\" was not reached"
					}
				}
				start = planned.setup.fold(sut_init, sut_step)
				{ start, timed: planned.timed }
			},
			run: |prepared| finish(prepared.timed.fold(prepared.start, sut_step)),
		})
	}

	## One fixed case with no size, such as a realistic document.
	scenario : { name : Str, setup : () -> a, run : a -> b } -> Target
	scenario = |config| {
		setup = config.setup
		run = config.run
		Bench.scenario!({ name: config.name, setup!: || setup(), run!: |value| run(value) })
	}

	## Effectful sibling of [`scenario`](#Bench.scenario).
	scenario! : { name : Str, setup! : () => a, run! : a => b } -> Target
	scenario! = |config| {
		setup! = config.setup!
		run! = config.run!
		Target.new_bench({
			name: config.name,
			kind: Scenario,
			run!: |_encoded| shared!(setup!(), Case, run!),
			plan: || { cases: [], max_growth: Unlimited, measure: Case },
		})
	}

	## Cases of the given sizes, each with seeds 1 to `count`: `count`
	## instances of every size, for a family whose inputs vary in cost at one
	## size, such as random formulas.
	##
	## ```roc
	## cases: Bench.seeded([25, 50, 100, 200], 8),
	## setup: |c| random_3sat(c.size, c.seed),
	## ```
	seeded : List(U64), U64 -> List({ size : U64, seed : U64 })
	seeded = |sizes, count| {
		var $out = List.with_capacity(sizes.len() * count)
		for size in sizes {
			var $seed = 1
			while $seed <= count {
				$out = $out.append({ size, seed: $seed })
				$seed = $seed + 1
			}
		}
		$out
	}

	## Runner internals: pass a run's input through the runner, which hands
	## the same box back. Outside the measurement.
	input! : Box(a) => Box(a)

	## Runner internals: start measuring a run.
	start! : () => {}

	## Runner internals: stop measuring a run.
	stop! : () => {}

	## Runner internals: hand the runner what a run leaves, after the
	## measurement; the runner hands it back, and it is released.
	done! : Box(a) => Box(a)

	## Runner internals: whether the runner wants this run's sizes.
	wants_size! : () => Bool

	## Runner internals: the sizes `measure` read in this run, encoded.
	size! : List(U8) => {}

	## Runner internals: one run of an empty workload, whose cost is the
	## floor the runner reports and subtracts.
	empty_run! : () => U8
	empty_run! = || {
		# Built as an application's scenario is, and passed through the
		# runner so the compiler cannot inline what it calls: the floor is
		# what a workload's own region costs around an identity `run`.
		empty = Box.unbox(Bench.input!(Box.box(Bench.scenario({ name: "empty", setup: || empty_input, run: |value| value }))))
		empty.run!([])
	}
}

# The floor's input is a refcounted list, as most inputs are, so the floor
# includes what sharing an input with `run` costs.
empty_input : List(U8)
empty_input = [1, 2, 3]

kind_of : Bench.Measure(a, b) -> [Case, Input, Output]
kind_of = |measure| match measure {
	Case => Case
	Input(_) => Input
	Output(_) => Output
}

cases : Str, List(c), Target.Growth, [Case, Input, Output], (c => U8) -> Target
	where [c.Fuzz.Encodable, c.Fuzz.Parseable(errs)]
cases = |name, declared, max_growth, measure, case!| Target.new_bench({
	name,
	kind: Workload,
	run!: |encoded| match Binary.decode(encoded) {
		Ok(case) => case!(case)
		Err(_) => crash "Bench.cases: the runner passed a case this workload cannot decode"
	},
	plan: || { cases: declared.map(Binary.encode), max_growth, measure },
})

report! : x, (x -> List(U8)) => {}
report! = |value, size| if Bench.wants_size!() {
	Bench.size!(size(value))
} else {
	{}
}

# The runner holds the input (`held`) and the result until the measurement
# has stopped, so their release is not counted and `run` shares its input.
shared! : a, Bench.Measure(a, b), (a => b) => U8
shared! = |input, measure, run!| {
	held = Bench.input!(Box.box(input))
	value = Box.unbox(held)
	match measure {
		Input(size) => report!(value, size)
		Case | Output(_) => {}
	}
	Bench.start!()
	result = run!(value)
	Bench.stop!()
	match measure {
		Output(size) => report!(result, size)
		Case | Input(_) => {}
	}
	_ = Bench.done!(Box.box({ input: held, result }))
	0
}

# `update!` owns the input: the box is released before the measurement, so
# the value it held is unique. What `update!` returns is released after it.
owned! : a, Bench.Measure(a, a), (a => a) => U8
owned! = |input, measure, update!| {
	value = Box.unbox(Bench.input!(Box.box(input)))
	match measure {
		Input(size) => report!(value, size)
		Case | Output(_) => {}
	}
	Bench.start!()
	result = update!(value)
	Bench.stop!()
	match measure {
		Output(size) => report!(result, size)
		Case | Input(_) => {}
	}
	_ = Bench.done!(Box.box(result))
	0
}
