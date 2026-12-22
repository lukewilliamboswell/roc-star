app [target] { pf: platform "../../../platform/main.roc" }

import pf.Fuzz
import pf.Star

# One failure of each kind that a search or an example finds, under
# names that a shell reads as something else. scripts/test_commands.roc runs
# every command it offers, then the ones that verify a fix against this file built with `broken` false.
broken = Bool.True

crashing = Fuzz.target_with({
	name: "it's \"$HOME\" & a parser",
	generator: Fuzz.str,
	test: |text| {
		if broken and text.count_utf8_bytes() > 6 {
			crash "the text is too long"
		}
		Fuzz.keep
	},
	show: Str.inspect,
	examples: [Fuzz.example({ name: "short", revision: "1", make: || "ab" })],
})

costly = Fuzz.target_with({
	name: "two words",
	generator: Fuzz.str,
	test: |text| {
		var $digits = []
		if broken {
			for byte in text.to_utf8() {
				$digits = $digits.append(byte.to_str())
			}
		}
		if $digits.len() > 1_000_000 {
			crash "no text is this long"
		}
		Fuzz.keep
	},
	show: Str.inspect,
	examples: [Fuzz.example({ name: "sixteen", revision: "1", make: || "abcdefghijklmnop" })],
}).with_budget([MaxAllocs(3)])

contract = Fuzz.target_with!({
	name: "100% checked",
	generator: Fuzz.u8,
	test!: |n| {
		Star.expect_crash_matching!(
			"adding past the end",
			"overflow",
			|| if broken {
				n
			} else {
				U8.highest.plus(1)
			},
		)
		Fuzz.keep
	},
	show: Str.inspect,
	examples: [Fuzz.example({ name: "low", revision: "1", make: || 1.U8 })],
})

## No input can show that this one is fixed: the target must run again.
goal = Fuzz.target_with!({
	name: "a goal",
	examples: [Fuzz.example({ name: "low", revision: "1", make: || 1.U8 })],
	generator: Fuzz.u8,
	test!: |_| {
		if !broken {
			Star.mark!("reached")
		}
		Fuzz.keep
	},
	show: Str.inspect,
}).with_goals(["reached"])

target = Star.suite([crashing, costly, contract, goal])
