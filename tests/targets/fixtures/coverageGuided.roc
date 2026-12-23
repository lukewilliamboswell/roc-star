app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz

# A planted bug that only coverage feedback finds. Each check is a branch of
# its own, so a guided search keeps the input that passes one check and
# mutates it into the next. A search without feedback has to guess all four
# bytes at once and does not get there in the attempts the tests allow.
# An input longer than a search makes keeps the target busy for a while, so that
# a test can interrupt a worker of the engine while it reads that input.
test : List(U8) -> U8
test = |bytes| {
	if bytes.len() > 5000 {
		return busy(bytes.len())
	}
	if byte(bytes, 0) == 'R' {
		if byte(bytes, 1) == 'O' {
			if byte(bytes, 2) == 'C' {
				if byte(bytes, 3) == '!' {
					crash "found the planted bug"
				}
				return 0
			}
			return 0
		}
		return 0
	}
	0
}

busy : U64 -> U8
busy = |seed| {
	var $state = seed
	var $left = 20000000000
	while $left > 0 {
		$state = U64.bitwise_xor(U64.shl_wrap($state, 7), $left)
		$left = $left - 1
	}
	U64.to_u8_wrap($state)
}

byte : List(U8), U64 -> U8
byte = |bytes, index| bytes.get(index) ?? 0

target = Fuzz.from_bytes({ name: "coverage-guided", examples: [], test })
