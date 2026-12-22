app [target] { pf: platform "../../../platform/main.roc" }

import pf.Bench
import pf.Star

# A suite without a target that takes inputs. One benchmark grows faster than
# it says and the other crashes. scripts/test_commands.roc runs the commands offered for
# it, builds it again with `broken` false, and runs the ones that verify a fix.
# It is also the program that a command which says APP.roc builds.
broken = Bool.True

slow = Bench.workload({
	name: "slow sum",
	cases: [64, 128, 256, 512, 1024],
	setup: |n| n,
	run: |n| {
		var $sum = 0
		for i in 0.U64..<n {
			for j in 0.U64..<(if (broken and n > 64) n else 64) {
				$sum = ($sum + i * j) % 1_000_003
			}
		}
		$sum
	},
	max_growth: Linear,
})

crashing = Bench.workload({
	name: "a crash",
	cases: [1],
	setup: |n| n,
	run: |n| if broken and n > 0 {
		crash "one is too many"
	} else {
		n
	},
})

target = Star.suite([slow, crashing])
