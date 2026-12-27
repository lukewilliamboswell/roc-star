app [target] { star: platform "../../../platform/main.roc" }

# The input of seed two crashes at every size, and the other seeds do not: the
# benchmark fails, whatever the other seeds cost.

import star.Bench

target = Bench.workload({
	name: "one seed crashes",
	cases: Bench.seeded([500, 1000, 2000, 4000, 8000], 3),
	setup: |c| List.repeat(c.seed, c.size),
	run: |xs| work(xs),
	max_growth: Linear,
})

work : List(U64) -> U64
work = |xs| {
	if xs.first() == Ok(2) {
		crash "seed two always crashes"
	}
	xs.fold(0.U64, |a, x| a.bitwise_xor(x))
}
