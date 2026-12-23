app [target] { star: platform "../../platform/main.roc" }

# Benchmark a function at growing sizes, and fail when its cost grows faster
# than it should.
#
# An address book import must keep one contact for each email address. With the
# ten contacts of a test, any way of doing that is instant. With a customer's
# hundred thousand, a slow way takes a quarter of a minute. This runs the
# function at seven sizes, works out how its cost grows, and compares that with
# the growth declared below.
#
# Run these from this directory:
#
#     roc build --debug main.roc
#     ./main bench --list          the sizes it will measure
#     ./main bench                 about ten seconds
#     ./main bench --max-size=2000 --time=0.2 --cpu-time=0.2
#                                  a quick look, in a second or two
#
# Build with `--debug`, so that the report can name functions and lines, and
# without `--fuzz`, which would slow the code being timed.
#
# To see it catch a bug, open Contacts.roc and look for the address in the
# contacts kept so far, where the code looks in `$seen`:
#
#     if !$kept.any(|other| other.email.caseless_ascii_equals(email)) {
#
# The test in that file still passes. Build again, and `bench` exits with
# status 1. It names the growth and the line that causes it, which is where to
# start; `./main bench --serve` opens the same profile in a browser:
#
#     max_growth NLogN: OVER: ns grow as quadratic against size
#     finding: ns grow as quadratic against size, faster than the declared
#     max_growth NLogN; carried by the closure at Contacts:13 89.3% (grows as quadratic)
#
# The growth is judged on instructions where the machine can count them, and
# on time (`ns`) elsewhere. Close busy programs before you trust a time.
#
# To measure your own code, replace `run`, and write a `setup` that builds the
# hardest input you expect at a given size.

import star.Bench
import Contacts

target = Bench.workload({
	name: "remove duplicate contacts",
	# Each size is double the last. A cost that doubles too is linear; one
	# that goes up four times is quadratic. Use at least five sizes, and make
	# the largest one big enough to take a millisecond or more.
	cases: [250, 500, 1000, 2000, 4000, 8000, 16000],
	# Building the input is not part of the measurement.
	setup: address_book,
	run: Contacts.dedupe,
	# One pass over the list with a lookup for each contact should be linear.
	# `NLogN` allows a little more, because looking things up gets slower when
	# a large set no longer fits in the processor's cache.
	max_growth: NLogN,
})

## An address book of `size` contacts with no duplicates. That is the hardest
## case: every contact is kept, so there is the most to compare with.
address_book : U64 -> List(Contacts.Contact)
address_book = |size| {
	var $contacts = List.with_capacity(size)
	var $n = 0
	while $n < size {
		$contacts = $contacts.append({ name: "Customer ${$n.to_str()}", email: "Customer.${$n.to_str()}@example.com" })
		$n = $n + 1
	}
	$contacts
}
