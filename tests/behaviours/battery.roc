app [target] { star: platform "../../platform/main.roc" }

# Small programs with a known answer, in pairs: one keeps a promise and the
# other breaks it. `scripts/test_behaviours.roc` builds this suite once and runs
# the commands of tests/behaviours.json against its members.

import star.Fuzz
import star.Model
import star.Solve
import star.Star

raw = |name, example, test| Fuzz.target_with({
	name,
	generator: Fuzz.raw_bytes,
	test,
	show: Str.inspect,
	examples: [Fuzz.example({ name: "seed", revision: "1", make: || example })],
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

## One copy of the input, and one copy for each byte of it.
linear = raw("linear", [1, 2, 3, 4], |bytes| if (copies(bytes, 1) == 0) Fuzz.reject else Fuzz.keep)

square = raw("square", [1, 2, 3, 4], |bytes| if (copies(bytes, bytes.len()) == 1) Fuzz.reject else Fuzz.keep)

## Any input of two bytes or more runs for minutes, or asks for 700 MB.
slow = raw("slow", [1], |bytes| if (bytes.len() > 1 and spin(100_000_000_000) == 0) Fuzz.reject else Fuzz.keep)

hungry = raw("hungry", [1], |bytes| if (bytes.len() > 1 and List.repeat(1.U8, 700_000_000).len() == 0) Fuzz.reject else Fuzz.keep)

## Marks two events: in the wrong order for an input that starts with 2, and
## for one that starts with 3, which it then rejects.
marks! : List(U8) => Fuzz.Outcome
marks! = |bytes| {
	first = bytes.first() ?? 0
	Star.trace_rules!([Before("open", "close")])
	if first == 2 or first == 3 {
		Star.mark!("close")
		Star.mark!("open")
	} else {
		Star.mark!("open")
		Star.mark!("close")
	}
	if (first == 3) Fuzz.reject else Fuzz.keep
}

marked = Fuzz.target_with!({
	name: "marks",
	examples: [Fuzz.example({ name: "seed", revision: "1", make: || [1] })],
	generator: Fuzz.raw_bytes,
	test!: marks!,
	show: Str.inspect,
})

no_examples = |name, test| Fuzz.target_with({ name, generator: Fuzz.raw_bytes, test, show: Str.inspect, examples: [] })

rejects = no_examples("rejects", |_| Fuzz.reject)

keeps = no_examples("keeps", |_| Fuzz.keep)

## Fails for every input of two bytes or more.
fails_when_explored = |bytes| if bytes.len() > 1 {
	crash "both have this bug"
} else {
	Fuzz.keep
}

fails = raw("fails", [1], fails_when_explored)

mutants = |name, baseline, test| Fuzz.mutants_target({
	name,
	baseline,
	mutants: [{ name: "the mutant", target: raw("mutant of ${name}", [1], test) }],
})

proof = |name, claim, budget| Solve.prove_target({
	name,
	vars: Solve.map2(Solve.u16, Solve.u16, |a, b| (a, b)),
	claim,
	variable_names: ["a", "b"],
	budget,
})

## `Add` until three, then the events in `after`.

counter = |name, after, turn, depth, rules| Model.explore_target({
	name,
	machine: {
		init: 0.U8,
		enabled: |n| if (n < 3) [Add] else if (n == 3) after else [Turn],
		step: |n, event| match event {
			Add => n + 1
			Turn => turn(n)
		},
		rules,
	},
	options: { depth, key: |n| n },
	show_state: |n| n.to_str(),
	show_event: Str.inspect,
	events: [Add, Turn],
	paired_target_name: "",
})

stay = |n| n

below_four = Model.always("below four", |n| n < 4)

rests_at_three = Model.at_rest("rests at three", |n| n == 3)

rests_at_nine = Model.at_rest("rests at nine", |n| n == 9)

ends_at_nine = Model.eventually("ends at nine", |n| n == 9)

ends_at_three = Model.eventually("ends at three", |n| n == 3)

three_leads_to_nine = Model.leads_to("three leads to nine", |n| n == 3, |n| n == 9)

seven_leads_to_zero = Model.leads_to("seven leads to zero", |n| n == 7, |n| n == 0)

one_leads_to_three = Model.leads_to("one leads to three", |n| n == 1, |n| n == 3)

target = Star.suite([
	linear,
	square,
	slow,
	hungry,
	marked,
	rejects,
	keeps,
	fails,
	mutants(
		"mutant dies",
		keeps,
		|_| {
			crash "only the mutant has this bug"
		},
	),
	mutants("mutant lives", keeps, |_| Fuzz.keep),
	mutants("mutant shares a bug", raw("broken baseline", [1], fails_when_explored), fails_when_explored),
	proof("product commutes", |(a, b)| a.times_wrap(b).eq(b.times_wrap(a)), 5),
	proof("sum commutes", |(a, b)| a.plus_wrap(b).eq(b.plus_wrap(a)), 100_000),
	proof("impossible premise", |(a, b)| a.lt(5).both(a.gt(10)).implies(b.eq(7)), 100_000),
	proof("possible premise", |(a, _)| a.lt(5).implies(a.lt(6)), 100_000),
	counter("three steps", [], stay, 9, [below_four]),
	counter("two of three steps", [], stay, 2, [below_four]),
	counter("stops where it may", [], stay, 9, [rests_at_three]),
	counter("stops where it may not", [], stay, 9, [rests_at_nine]),
	counter("turns forever", [Turn], stay, 9, [ends_at_nine]),
	counter("arrives", [], stay, 9, [ends_at_three]),
	counter("never answers", [Turn], stay, 9, [three_leads_to_nine]),
	counter("answers", [], stay, 9, [one_leads_to_three]),
	counter("nobody asks", [], stay, 9, [seven_leads_to_zero]),
])
