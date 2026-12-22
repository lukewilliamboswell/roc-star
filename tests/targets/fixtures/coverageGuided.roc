app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz

# A planted bug that only coverage feedback finds. Each check is a branch of
# its own, so a guided search keeps the input that passes one check and
# mutates it into the next. A search without feedback has to guess all four
# bytes at once and does not get there in the attempts the tests allow.
test : List(U8) -> U8
test = |bytes| {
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

byte : List(U8), U64 -> U8
byte = |bytes, index| bytes.get(index) ?? 0

target = Fuzz.from_bytes({ name: "coverage-guided", examples: [], test })
