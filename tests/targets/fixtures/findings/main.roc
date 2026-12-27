## Every way a suite member can end other than a full pass. The recording of
## this suite must say what happened to each; see
## `tests/native/suite_artifact.zig`.
app [target] { star: platform "../../../../platform/main.roc" }

import star.Bench
import star.Fuzz
import star.Model
import star.Solve
import star.Star
import Engine

## A counter that may climb to `top`. It leaves one event out at each end, so
## the events enabled before and after a step differ there.
counter : U64, List(Model.Rule(U64, [Up, Down], Bool)) -> Model.Machine(U64, [Up, Down])
counter = |top, rules| {
	init: 0,
	enabled: |n| if n == 0 {
		[Up]
	} else if n >= top {
		[Down]
	} else {
		[Up, Down]
	},
	step: |n, event| match event {
		Up => n + 1
		Down => n - 1
	},
	rules,
}

search = |name, machine, depth| Model.explore_target({
	name,
	machine,
	options: { depth, key: |n| n },
	show_state: |n| n.to_str(),
	show_event: Str.inspect,
	state_fields: |n| [{ key: "count", value: n.to_str() }],
	events: [Up, Down],
})

below_ten = Model.always("count stays below ten", |n| n < 10)

fingerprinted = Model.explore_target({
	name: "conditional search",
	machine: counter(4, [below_ten, Model.sometimes("reaches nine", |n| n == 9)]),
	options: { depth: 20, key: |n| n, dedup: Fingerprint128(|n| (n, n)) },
	show_state: |n| n.to_str(),
	show_event: Str.inspect,
	events: [Up, Down],
})

mutants = |name, baseline, variants| Model.mutants_target({
	name,
	baseline,
	mutants: variants,
	options: { depth: 20, key: |n| n },
	show_state: |n| n.to_str(),
	show_event: Str.inspect,
	events: [Up, Down],
	seconds_per_mutant: 5,
})

symbolic = Model.prove_inductive_target({
	name: "goal beyond the symbolic depth",
	machine: Model.auto_symbolic_machine({
		vars: Solve.u16,
		init: Solve.Uint.from_u16(0),
		actions: [
			Model.symbolic_action(Up, |n| n.lt(Solve.num(1000)), |n| n + 1),
			Model.symbolic_action(Down, |n| n.gt(Solve.num(0)), |n| n - 1),
		],
		rules: [
			Model.always("at most a thousand", |n| n.lte(Solve.num(1000))),
			Model.sometimes("reaches forty", |n| n.eq(Solve.num(40))),
		],
	}),
	show_state: Str.inspect,
	show_event: Str.inspect,
	budget: Solve.default_budget,
	check_goals: CheckWithin(3),
})

on_bytes = |name, examples, test!| Fuzz.target_with!({
	name,
	examples: examples.map(|item| Fuzz.example({ name: item.name, revision: "1", make: || item.bytes })),
	generator: Fuzz.list(Fuzz.u8, 64),
	test!,
	show: Str.inspect,
})

crashes = on_bytes(
	"property crashes",
	[{ name: "two bytes", bytes: [2, 2] }],
	|bytes| {
		if bytes.len() == 2 {
			crash "expected an odd length, got ${bytes.len().to_str()}"
		}
		Fuzz.keep
	},
)

wrong_crash = on_bytes(
	"crash with another message",
	[{ name: "contract", bytes: [1] }],
	|bytes| {
		Star.expect_crash_matching!(
			"rejects",
			"index out of range",
			|| {
				if !bytes.is_empty() {
					crash "list was empty"
				}
			},
		)
		Fuzz.keep
	},
)

no_crash = on_bytes(
	"expected crash missing",
	[{ name: "contract", bytes: [1] }],
	|bytes| {
		Star.expect_crash_matching!("rejects", "index out of range", || bytes.len())
		Fuzz.keep
	},
)

over_budget = on_bytes(
	"allocation budget exceeded",
	[{ name: "four bytes", bytes: [1, 2, 3, 4] }],
	|bytes| {
		if List.repeat(1.U64, bytes.len() * 10).append(3).len() == 0 {
			crash "a list of ten or more is empty"
		}
		Fuzz.keep
	},
).with_budget([MaxAllocBytes(100)])

out_of_order = on_bytes(
	"marks out of order",
	[{ name: "swapped", bytes: [1] }],
	|_| {
		Star.trace_rules!([Before("open", "close")])
		Star.mark!("close")
		Star.mark!("open")
		Fuzz.keep
	},
)

## A profile over inputs whose cost is in the application's own `Engine`.
engine_input = Fuzz.target_with({
	name: "engine positions",
	examples: [Fuzz.example({ name: "long", revision: "1", make: || 60_000.U32 })],
	generator: Fuzz.u32,
	test: |turns| if Engine.positions(turns.to_u64() % 100_000).len() == turns.to_u64() % 100_000 {
		Fuzz.keep
	} else {
		crash "a turn was lost"
	},
	show: Str.inspect,
})

quadratic : U64 -> U64
quadratic = |size| {
	var $sum = 0.U64
	var $i = 0.U64
	while $i < size * size {
		$sum = ($sum * 31 + $i) % 1_000_003
		$i = $i + 1
	}
	$sum
}

target = Star.suite([
	search("search stopped by its depth", counter(20, [below_ten, Model.sometimes("reaches nineteen", |n| n == 19)]), 5),
	search("rule broken after ten steps", counter(20, [below_ten, Model.sometimes("reaches three", |n| n == 3)]), 30),
	search("goal out of reach", counter(5, [below_ten, Model.sometimes("reaches nine", |n| n == 9)]), 30),
	search(
		"step crashes",
		{
			..counter(9, [below_ten]),
			step: |n, event| match event {
				Up => if n == 3 {
					crash "stepped off the end"
				} else {
					n + 1
				}
				Down => n - 1
			},
		},
		30,
	),
	fingerprinted,
	mutants(
		"mutant survives",
		counter(5, [below_ten]),
		[
			{ name: "climbs past ten", machine: counter(20, [below_ten]) },
			{ name: "stops at four", machine: counter(4, [below_ten]) },
		],
	),
	mutants("mutation baseline fails", counter(20, [below_ten]), [{ name: "stops at four", machine: counter(4, [below_ten]) }]),
	symbolic,
	Solve.prove_target({
		name: "claim refuted",
		vars: Solve.u8,
		claim: |x| x.lt(Solve.num(200)),
		variable_names: ["x"],
	}),
	Solve.enumerate_target({
		name: "enumeration cut off",
		vars: Solve.u8,
		claim: |x| x.gt(Solve.num(10)),
		limit: 3,
	}),
	crashes,
	wrong_crash,
	no_crash,
	over_budget,
	out_of_order,
	engine_input,
	Bench.workload({
		name: "growth over its limit",
		cases: [32.U64, 64, 128, 256, 512],
		setup: |size| size,
		run: quadratic,
		max_growth: Linear,
	}),
	Bench.workload({
		name: "too few sizes to judge",
		cases: [500.U64, 1000],
		setup: |size| size,
		run: |size| Engine.positions(size),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "largest size crashes",
		cases: [10.U64, 100, 1000],
		setup: |size| size,
		run: |size| if size == 1000 {
			crash "too large"
		} else {
			Engine.positions(size)
		},
	}),
])
