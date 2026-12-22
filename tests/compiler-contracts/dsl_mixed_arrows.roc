app [target] { pf: platform "../../platform/main.roc" }

import pf.Fuzz
import pf.Solve

# `=>` beside `<=>` without brackets reads two ways in the Solve expression DSL
# and must be rejected during `roc check` via `from_quote`.
claim : Solve.Claim
claim = "true => false <=> true"

test : List(U8) -> U8
test = |_data| {
	_ = claim
	0
}

target = Fuzz.from_bytes({ examples: [], name: "dslMixedArrows", test })
