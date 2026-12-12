app [target] { pf: platform "../../platform/main.roc" }

import pf.Fuzz
import pf.Solve

# Unparenthesized `a < b == c < d` is ambiguous in the Solve expression DSL
# and must be rejected during `roc check` via `from_quote`.
claim : Solve.Claim
claim = "1 < 2 == 3 < 4"

test : List(U8) -> U8
test = |_data| {
	_ = claim
	0
}

target = Fuzz.from_bytes({ examples: [], name: "dslAmbiguousChain", test })
