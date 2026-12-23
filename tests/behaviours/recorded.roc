app [target] { star: platform "../../platform/main.roc" }

# A check of recorded runs, benchmarks, and a suite that is stopped, for the
# commands of tests/behaviours.json. This program is built without `--fuzz`,
# because times are not judged in an instrumented build.

import star.Bench
import star.Fuzz
import star.Model
import star.Star

## `Pay` counts the payments and `Ship` the parcels.
shop = {
	init: { paid: 0, shipped: 0 },
	enabled: |_| [],
	step: |state, event| match event {
		Pay => { ..state, paid: state.paid + 1 }
		Ship => { ..state, shipped: state.shipped + 1 }
	},
	rules: [
		Model.always("nothing ships before it is paid", |state| state.shipped <= state.paid),
		Model.sometimes("a parcel ships", |state| state.shipped > 0),
	],
}

orders = Model.trace_target({
	name: "orders",
	machine: shop,
	needs: [],
	decode: |{ meta: _, rows }| Model.map_rows(
		rows,
		|row| match row.payload {
			"pay" => Ok(Pay)
			"ship" => Ok(Ship)
			other => Err("no such event: ${other}")
		},
	),
	allows: |_, _| Ok({}),
	finished: |_| Bool.True,
	examples: [],
})

spin : U64 -> U64
spin = |times| {
	var $n = 0
	var $x = 1
	while $n < times {
		$x = $x.times_wrap(6364136223846793005).plus_wrap(1)
		$n = $n + 1
	}
	$x
}

## The input of the second seed crashes at every size.
one_bad_seed = Bench.workload({
	name: "one seed crashes",
	cases: Bench.seeded([64, 128, 256], 3),
	setup: |case| case,
	run: |case| if case.seed == 2 {
		crash "seed two crashes"
	} else {
		spin(case.size)
	},
})

## Two sizes are too few to check a growth limit, and four are enough.
four_sizes = Bench.workload({ name: "four sizes", cases: [1000, 2000, 4000, 8000], setup: |size| size, run: |size| spin(size * 100), max_growth: Linear })

no_cases = Bench.workload({ name: "no cases", cases: [], setup: |size| size, run: |size| spin(size * 100), max_growth: Linear })

two_sizes = Bench.workload({ name: "two sizes", cases: [1000, 2000], setup: |size| size, run: |size| spin(size * 100), max_growth: Linear })

## Two functions call each other in an order that the bits of `path` give, and
## each allocates at every level, so nearly every allocation has a call stack of
## its own. The run holds little memory; a recording of its stacks holds much more.
left : U64, U64 -> U64
left = |depth, path| List.repeat(path, 4).len() + (if (depth == 0) 0 else below(depth - 1, path))

right : U64, U64 -> U64
right = |depth, path| List.repeat(path, 5).len() + (if (depth == 0) 1 else below(depth - 1, path))

below : U64, U64 -> U64
below = |depth, path| if (path % 2 == 0) left(depth, path // 2) else right(depth, path // 2)

sizes = [64, 128, 256, 512, 1024, 2048]

workload = |name, cases, run| Bench.workload({ name, cases, setup: |size| size, run })

## Three members for a suite that is stopped during the second.
search = |name, last, step| Model.explore_target({
	name,
	machine: { init: 0.U64, enabled: |n| if (n < last) [Add] else [], step: |n, Add| step(n), rules: [Model.always("in range", |n| n <= last)] },
	options: { depth: last + 1, key: |n| n },
	show_state: |n| n.to_str(),
	show_event: Str.inspect,
	events: [Add],
	paired_target_name: "",
})

property = |name, test| Fuzz.target_with({
	name,
	generator: Fuzz.raw_bytes,
	test,
	show: Str.inspect,
	examples: [Fuzz.example({ name: "seed", revision: "1", make: || [1] })],
})

target = Star.suite([
	search("three steps", 3, |n| n + 1),
	search("a search of days", 100_000_000, |n| if (spin(1_000_000) == 0) n else n + 1),
	property(
		"fails at once",
		|_| {
			crash "a known bug"
		},
	),
	orders,
	workload("steady", sizes, |size| spin(size * 100)),
	workload("steep", sizes, |size| spin(size * size)),
	workload(
		"crashes at 32",
		[8, 16, 32, 64],
		|size| if size == 32 {
			crash "too long"
		} else {
			spin(size)
		},
	),
	Bench.workload({
		name: "crash with too few sizes",
		cases: [1],
		setup: |size| size,
		run: |size| if size > 0 {
			crash "the measured code failed"
		} else {
			size
		},
		max_growth: Linear,
	}),
	one_bad_seed,
	two_sizes,
	no_cases,
	four_sizes,
	# 96 MiB that are never written and freed at once: the process never shows
	# them.
	workload("brief peak", [8, 96], |size| List.with_capacity(size * 1024 * 1024).append(1.U8).len()),
	workload("many stacks", [64], |size| (0.U64).until(size).fold(0.U64, |sum, path| sum + left(900, path))),
	Bench.workload({ name: "costly setup", cases: [1000], setup: |size| List.repeat(size, 100).map(|n| List.repeat(n, size)), run: |lists| lists.len() }),
	workload("never ends at 16", [8, 16], |size| if (size == 16) spin(100_000_000_000) else spin(1000)),
])
