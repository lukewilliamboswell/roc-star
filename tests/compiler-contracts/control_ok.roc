app [target] { pf: platform "../../platform/main.roc" }

import pf.Fuzz
import pf.Solve

claim : Solve.Claim
claim = "let a = 1 in let b = 2 in a < b"

test : List(U8) -> U8
test = |_data| {
	_ = claim
	0
}

target = Fuzz.from_bytes({ examples: [], name: "contractControlOk", test })
