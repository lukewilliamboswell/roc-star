app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz
import star.Star

# The first byte picks a way for an input to end that the host has to tell
# apart. `scripts/test_targets.roc` runs each one through several commands.
behave! : U8 => Fuzz.Outcome
behave! = |byte| {
	Star.count!("done", 1)
	Star.forbidden!("wrote")
	match byte {
		'r' => {
			Star.mark!("wrote")
			return Fuzz.reject
		}
		'f' => Star.mark!("wrote")
		'l' => {
			if spin(2000000000, byte.to_u64()) == 1 {
				return Fuzz.reject
			}
			Star.expect_crash_matching!("late", "boom", || crash "boom")
		}
		'd' => if deep(4000000000, byte.to_u64()) == 1 {
			return Fuzz.reject
		}
		'h' => if List.repeat(7.U64, 1152921504606846976 + byte.to_u64()).len() == 1 {
			return Fuzz.reject
		}
		_ => {}
	}
	Star.mark!("done")
	Fuzz.keep
}

## Takes about a second.
spin : U64, U64 -> U64
spin = |n, seed| {
	var $i = 0
	var $a = seed
	while $i < n {
		$a = ($a.shl_wrap(5).bitwise_xor($a.shr_zf_wrap(3))).bitwise_xor($i)
		$i = $i + 1
	}
	$a
}

## Overflows the stack.
deep : U64, U64 -> U64
deep = |n, salt| if (n == 0) salt else (deep(n - 1, salt + n) * 3) + (deep(n % 2, n) % 7)

target = Fuzz.target_with!({
	name: "engine-boundary",
	examples: [],
	generator: Fuzz.u8,
	test!: behave!,
	show: Str.inspect,
})
