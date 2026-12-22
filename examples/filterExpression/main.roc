app [target] { star: platform "../../platform/main.roc" }

# Search for the input that uses the most stack, and fail when it uses more
# than the code is allowed.
#
# The filter box above a table takes text such as `open and (ada or grace)`.
# Its parser calls itself for every bracket, so the user decides how deep it
# goes, and a request with enough brackets in it could take the server down.
# You could guess at such inputs. Here the fuzzer looks for them: it keeps
# whatever used the most stack so far, and tries to make it worse.
#
# Run these from this directory:
#
#     roc build --fuzz main.roc
#     ./main run --maximize=stack-bytes --time=10
#     ./main cost                  what the worst input it found costs
#     ./main show .roc-star/worst/stack-bytes
#
# The search passes. The parser gives up after 16 brackets inside each other,
# so nothing it tried came near the budget. The worst input it found is a row
# of brackets, which is the kind of thing to learn before a user does.
#
# To see it catch a bug, open Filter.roc and raise `max_depth` to 1000, as
# somebody might when a customer asks for it. The tests in that file still
# pass, and so does `./main check`. Build again, and the search finds a filter
# that is over the budget:
#
#     filter-box: failed
#       stack-bytes is over its budget of 65536
#       input: "((((((((((((((((((((((((((((((((((((((((((((((((((((((((( ...
#
# To guard your own code, replace `test`, and choose a budget. `MaxAllocs` and
# `MaxPeakLiveBytes`, for example, limit memory in the same way.

import star.Fuzz
import Filter

## Text that somebody might type: up to 400 words, brackets and spaces, in any
## order. Most of it is not a correct filter, and the parser must cope with
## that too.
typed : Fuzz.Generator(Str)
typed = Fuzz.map(Fuzz.list(Fuzz.u64_in(0, 5), 400), |picks| Str.join_with(picks.map(piece), ""))

piece : U64 -> Str
piece = |pick| ["(", ")", "ada", " ", " and ", " or "].get(pick) ?? ""

target = Fuzz.target_with({
	name: "filter-box",
	generator: typed,
	# There is nothing to compare the answer with. The question is only what
	# it costs to get one, and the budget below judges that.
	test: |text| {
		_ = Filter.parse(text)
		Fuzz.keep
	},
	show: Str.inspect,
	examples: [Fuzz.example({ name: "two groups", revision: "1", make: || "(ada or grace) and (open or late)" })],
}).with_budget([
	# The server gives each request a small stack. This is the parser's part.
	MaxStackBytes(65_536),
])
