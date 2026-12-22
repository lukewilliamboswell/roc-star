app [target] { star: platform "../../../platform/main.roc" }

# One workload keeps its limit. The others grow too fast for theirs, one of
# them on too few sizes to judge a time. `down` calls itself, so its stacks are
# as deep as its input is large.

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
		name: "quadratic on three sizes",
		cases: [400, 800, 1600],
		setup: numbers,
		run: |xs| pairs(xs),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "deep",
		cases: [500, 1000, 2000, 4000],
		setup: |n| n,
		run: |n| down(n),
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
