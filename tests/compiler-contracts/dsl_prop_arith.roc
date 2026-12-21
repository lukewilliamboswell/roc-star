app [target] { pf: platform "../../platform/main.roc" }

import pf.Fuzz
import pf.Solve

# `Solve.Prop` requires a boolean (Claim) expression; numeric expressions must
# be rejected during `roc check` via `from_quote`.
prop : Solve.Prop
prop = "1 + 2"

test : List(U8) -> U8
test = |_data| {
	_ = prop
	0
}

target = Fuzz.from_bytes({ examples: [], name: "dslPropArith", test })
