app [target] { pf: platform "../../../platform/main.roc" }

import pf.Bench
import pf.Fuzz
import pf.Model
import pf.Star

# A small program for each result after which roc-star offers a command.
# tests/native/offered_commands.zig brings each result about and runs the commands.

raw = |name, examples, test| Fuzz.target_with({
	name,
	generator: Fuzz.raw_bytes,
	test,
	show: Str.inspect,
	examples: examples.map(|bytes| Fuzz.example({ name: "seed", revision: "1", make: || bytes })),
})

## Copy `bytes` this many times. The sum keeps the copies from being removed.
copies : List(U8), U64 -> U64
copies = |bytes, times| {
	var $sum = 0
	var $n = 0
	while $n < times {
		$sum = $sum + List.append(bytes, 1).len()
		$n = $n + 1
	}
	$sum
}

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

linear = raw("linear", [[1, 2, 3, 4]], |bytes| if (copies(bytes, 1) == 0) Fuzz.reject else Fuzz.keep)

## One copy of the input for each byte of it.
square = raw("square", [[1, 2, 3, 4]], |bytes| if (copies(bytes, bytes.len()) == 1) Fuzz.reject else Fuzz.keep)

keeps = raw("keeps", [], |_| Fuzz.keep)

## Holds 12 MiB. That is under a limit that a campaign can start with, but
## together with what the campaign itself holds it is over.
holds = raw("holds", [], |bytes| if (List.repeat(1.U8, 12 * 1024 * 1024 + bytes.len()).len() == 1) Fuzz.reject else Fuzz.keep)

fails_when_explored = |bytes| if bytes.len() > 1 {
	crash "two bytes or more"
} else {
	Fuzz.keep
}

fails = raw("fails", [[1]], fails_when_explored)

## The first input that a search tries is empty.
fails_on_nothing = raw(
	"fails on nothing",
	[],
	|_| {
		crash "any input fails"
	},
)

## An input of four to seven bytes fails for another reason than a longer one.
two_reasons = raw(
	"two reasons",
	[],
	|bytes| if bytes.len() >= 8 {
		crash "too long"
	} else if bytes.len() >= 4 {
		crash "of a middle length"
	} else {
		Fuzz.keep
	},
)

bad_example = raw("bad example", [[9]], |bytes| if (bytes.first() == Ok(9)) Fuzz.reject else Fuzz.keep)

goals = Fuzz.target_with!({
	name: "goals",
	examples: [Fuzz.example({ name: "seed", revision: "1", make: || [1] })],
	generator: Fuzz.raw_bytes,
	test!: |_| {
		Star.mark!("reached")
		Fuzz.keep
	},
	show: Str.inspect,
}).with_goals(["reached", "out of reach"])

mutant = Fuzz.mutants_target({ name: "a mutant", baseline: keeps, mutants: [{ name: "it fails", target: raw("the mutant", [[1]], fails_when_explored) }], seconds_per_mutant: 1 })

orders = |name, examples| Model.trace_target({
	name,
	machine: {
		init: 0,
		enabled: |_| [],
		step: |paid, event| match event {
			Pay => paid + 1
			Ship => paid - 1
		},
		rules: [Model.always("nothing ships before it is paid", |paid| paid >= 0.I64), Model.sometimes("an order is paid", |paid| paid > 0)],
	},
	needs: [],
	decode: |{ meta: _, rows }| Model.map_rows(rows, |row| if (row.payload == "pay") Ok(Pay) else Ok(Ship)),
	allows: |_, _| Ok({}),
	finished: |_| Bool.True,
	examples,
})

## A run with one event, as `validate` saves it.
saved_run = |event| Str.to_utf8(
	\\{"recording":{"version":1,"records":1,"lost":0,"ended":1,"rows":1,"meta":{}}}
	\\{"seq":1,"payload":"${event}"}
)

sizes = [64, 256]

workload = |name, run| Bench.workload({ name, cases: sizes, setup: |size| size, run })

target = Star.suite([
	linear,
	square,
	keeps,
	holds,
	fails,
	fails_on_nothing,
	two_reasons,
	bad_example,
	goals,
	mutant,
	orders("orders", []),
	orders("saved orders", [Fuzz.saved({ name: "a paid order", revision: "1", bytes: saved_run("pay") })]),
	orders("broken orders", [Fuzz.saved({ name: "an unpaid order", revision: "1", bytes: saved_run("ship") })]),
	workload("steep", |size| copies(List.repeat(1, size), size)),
	workload(
		"crashes at 256",
		|size| if size == 256 {
			crash "too long"
		} else {
			spin(size)
		},
	),
])
