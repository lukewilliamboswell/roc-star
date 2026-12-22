app [target] { star: platform "../../../platform/main.roc" }

import star.Bench
import star.Fuzz
import star.Star

## Two functions call each other in an order that the bits of `path` give, and
## each allocates at every level, so nearly every allocation has a call stack of
## its own. The run holds little memory; a recording of its stacks holds much.
left : U64, U64 -> U64
left = |depth, path| {
	here = List.repeat(path, 4)
	below = if depth == 0 {
		0
	} else if path % 2 == 0 {
		left(depth - 1, path // 2)
	} else {
		right(depth - 1, path // 2)
	}
	below + here.len()
}

right : U64, U64 -> U64
right = |depth, path| {
	here = List.repeat(path, 5)
	below = if depth == 0 {
		1
	} else if path % 2 == 0 {
		left(depth - 1, path // 2)
	} else {
		right(depth - 1, path // 2)
	}
	below + here.len()
}

stacks = |name, paths| Bench.workload({
	name,
	cases: [paths],
	setup: |n| n,
	run: |n| (0.U64).until(n).fold(0.U64, |sum, path| sum + left(900, path)),
})

inputs = Fuzz.from_bytes({
	name: "inputs",
	examples: [Fuzz.example({ name: "one", revision: "1", make: || [1.U8] })],
	test: |bytes| if bytes.len() < 1000 {
		0
	} else {
		1
	},
})

target = Star.suite([stacks("many stacks", 64), stacks("fewer stacks", 4), inputs])
