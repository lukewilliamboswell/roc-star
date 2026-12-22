app [target] { star: platform "../../../platform/main.roc" }

# One workload keeps its limit. The others grow too fast for theirs, one of
# them on too few sizes to fail a time, and one on too few to measure any
# growth. `down` calls itself, so its stacks are
# as deep as its input is large. `instant` is shorter than a tick of the
# Windows clock. Nothing says that the last two have integers for cases, so Roc
# makes them Dec.

import star.Bench
import star.Star

target = Star.suite([
	Bench.workload({
		name: "linear",
		cases: [4000, 8000, 16000, 32000, 64000],
		setup: numbers,
		run: |xs| total(xs),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "quadratic",
		cases: [200, 400, 800, 1600, 3200],
		setup: numbers,
		run: |xs| pairs(xs),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "quadratic on four sizes",
		cases: [400, 800, 1600, 3200],
		setup: numbers,
		run: |xs| pairs(xs),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "three sizes",
		cases: [400, 800, 1600],
		setup: numbers,
		run: |xs| total(xs),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "no cases",
		cases: [],
		setup: numbers,
		run: |xs| total(xs),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "deep",
		cases: [500, 1000, 2000, 4000],
		setup: |n| n,
		run: |n| down(n),
	}),
	Bench.workload({
		name: "instant",
		cases: [256.U64, 1024, 4096, 16384, 65536],
		setup: |n| List.repeat(1.U8, n),
		run: |xs| xs.len(),
		max_growth: Constant,
	}),
	Bench.workload({
		name: "sizes without a type",
		cases: [4096, 1024, 16384, 65536, 32768],
		setup: |n| numbers(n.to_u64_wrap()),
		run: |xs| total(xs),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "fractions",
		cases: [1.5, 10.5, 9.5],
		setup: |n| n,
		run: |n| n * n,
		max_growth: Constant,
	}),
])

numbers : U64 -> List(U64)
numbers = |n| List.repeat(7, n)

total : List(U64) -> U64
total = |xs| xs.fold(0, |sum, x| (sum + x * 31) % 1000003)

pairs : List(U64) -> U64
pairs = |xs| xs.fold(0, |sum, x| (sum + xs.fold(x, |inner, y| (inner * 31 + y) % 1000003)) % 1000003)

down : U64 -> U64
down = |n| if (n == 0) 0 else (down(n - 1) * 31 + n) % 1000003
