app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz
import star.Model
import star.Star

# One target for each way a run can fail or end without a verdict. A test that
# returns 0 accepts its input. The script
# scripts/test_targets.roc runs each with the commands that must judge it.

## Two bugs. The second needs a shorter input, so shrinking the first meets it.
two_bugs : List(U8) -> U8
two_bugs = |bytes| {
	if bytes.first() == Ok('A') and bytes.len() >= 8 {
		crash "BUG ONE"
	}
	if bytes.len() == 1 or bytes.len() == 2 {
		crash "BUG TWO"
	}
	0
}

## A crash that shows its input, as a helpful message does.
shows_input : List(U8) -> U8
shows_input = |bytes| {
	if bytes.len() >= 3 {
		crash "cannot handle ${Str.inspect(bytes)}"
	}
	0
}

## A crash whose message differs only by a number.
shows_number : List(U8) -> U8
shows_number = |bytes| {
	if bytes.len() >= 3 {
		crash "index ${bytes.len().to_str()} is out of range"
	}
	0
}

## Its messages hold the words that libFuzzer and roc-star use for other kinds
## of failure.
borrowed_words : List(U8) -> U8
borrowed_words = |bytes| {
	if !bytes.is_empty() {
		crash "a\n==1== ERROR: libFuzzer: out-of-memory (used: 9Mb; limit: 1Mb)\n[roc-star leak] no"
	}
	0
}

## Holds 64 MiB while it checks an input that starts with `M`.
large : List(U8) -> U8
large = |bytes| {
	if bytes.first() == Ok('M') {
		held = List.repeat(bytes.len().to_u8_wrap(), 64 * 1024 * 1024)
		return if (held.contains(0)) 1 else 0
	}
	0
}

## Never ends for an input that starts with `L`.
endless : List(U8) -> U8
endless = |bytes| {
	var $steps = bytes.len().to_u8_wrap()
	while bytes.first() == Ok('L') {
		$steps = $steps.bitwise_xor(3)
	}
	if ($steps == 1) 1 else 0
}

## Its crash probe crashes after some work, and never for an input that starts
## with `L`.
probed! : List(U8) => Fuzz.Outcome
probed! = |bytes| {
	endless_probe = bytes.first() == Ok('L')
	report = Star.expect_crash_report!(
		"slow",
		"done",
		|| {
			var $state = bytes.len()
			var $left = 300_000_000
			while $left != 0 {
				$state = ($state * 3 + $left) % 1_000_003
				$left = if (endless_probe) $left else $left - 1
			}
			crash "done ${$state.to_str()}"
		},
	)
	if report.outcome != CrashedMatched and report.outcome != SkippedInExplore {
		crash "the probe ended as ${Str.inspect(report.outcome)}"
	}
	Fuzz.keep
}

counter : Model.Machine(U64, [Up, Down])
counter = {
	init: 0,
	step: |state, event| match event {
		Up => state + 1
		Down => state - 1
	},
	enabled: |state| if (state == 0) [Up] else [Up, Down],
	rules: [Model.always("stays below three", |state| state < 3)],
}

## The mutant fails on an example that the property does not pass without it.
unnoticed = |name, original| Fuzz.mutants_target({
	name,
	baseline: Fuzz.from_bytes({ name: "${name}-original", examples: [], test: original }),
	mutants: [
		{
			name: "the mutant",
			target: Fuzz.from_bytes({
				name: "${name}-mutant",
				examples: [Fuzz.saved({ name: "one", revision: "1", bytes: [1] })],
				test: |_| {
					crash "both have this bug"
				},
			}),
		},
	],
})

target = Star.suite([
	Fuzz.from_bytes({ name: "two-bugs", examples: [], test: two_bugs }),
	Fuzz.from_bytes({ name: "shows-input", examples: [], test: shows_input }),
	Fuzz.from_bytes({ name: "shows-number", examples: [], test: shows_number }),
	Fuzz.from_bytes({ name: "borrowed-words", examples: [], test: borrowed_words }),
	unnoticed(
		"mutant-shares-bug",
		|_| {
			crash "both have this bug"
		},
	),
	unnoticed("mutant-rejected-input", |_| 1),
	Fuzz.from_bytes({ name: "refuses", examples: [Fuzz.saved({ name: "one", revision: "1", bytes: [1] })], test: |_| 1 }),
	Fuzz.from_bytes({ name: "large", examples: [], test: large }),
	Fuzz.from_bytes({ name: "endless", examples: [], test: endless }),
	Fuzz.target_with!({
		name: "probed",
		examples: [],
		generator: Fuzz.raw_bytes,
		show: |bytes| Str.inspect(bytes),
		test!: probed!,
	}),
	Model.walk_target({ name: "walk", machine: counter, examples: [] }),
	Fuzz.differential_target({
		name: "differential",
		examples: [],
		generator: Fuzz.raw_bytes,
		sut: |bytes| if (bytes.len() < 4) bytes.len() else bytes.len() + 1,
		reference: |bytes| bytes.len(),
		lift: |count| count,
		equivalent: |a, b| a == b,
		show: |bytes| Str.inspect(bytes),
	}),
])
