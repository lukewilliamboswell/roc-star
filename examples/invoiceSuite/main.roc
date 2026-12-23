app [target] { star: platform "../../platform/main.roc" }

# Check one module in three ways, in one run with one report.
#
# Splitting a bill between people must not lose a cent, must be fair, and must
# be quick. A proof, a fuzz property and a benchmark each answer one of those
# well. A suite puts them in one program that runs them all and keeps what
# they found in one file, which you can open in a browser.
#
# Run these from this directory:
#
#     roc build --fuzz --debug main.roc            about half a minute
#     ./main suite --db=invoice.sqlite --time=5
#     ./main serve invoice.sqlite
#
# `suite` prints a line for each check, and one for a profile of the property,
# which shows where its time goes. The part of each line that matters is:
#
#     [verified] solve three-shares-add-up: 1/1 proved
#     [verified] fuzz any-split-is-fair
#     [verified/caveat] profile any-split-is-fair: verified
#     [verified/caveat] bench_workload split-between-many: verified
#
# The caveat is that `--fuzz` slows the code down. Build with `--debug` alone
# for times you can trust, and the suite then checks only the example below.
#
# To see it catch a bug, open Invoice.roc and round every share down by itself:
#
#     share = |total, people, _person| total // people
#
# The test in that file still passes. Build again, and give the new report a
# name of its own, because `suite` does not write over an old one:
#
#     ./main suite --db=bug.sqlite --time=5
#
# The proof and the property both find a bill whose shares do not add up to it:
#
#     [finding] solve three-shares-add-up: 0/1 proved
#     [finding] fuzz any-split-is-fair
#     [error] profile any-split-is-fair: [roc crashed] the shares add up to 999, not 1000
#     [verified/caveat] bench_workload split-between-many: verified
#
# To check your own module, start with the property, which suits any code. Add
# a proof where the code is whole-number arithmetic, and a benchmark where
# somebody waits for it.

import star.Bench
import star.Fuzz
import star.Solve
import star.Star
import Invoice

## Nothing is lost. The solver answers for every bill up to a million dollars,
## split between three. It handles a fixed number of steps, so the number of
## people is fixed here, and the property below tries the others.
adds_up = Solve.prove_target({
	name: "three-shares-add-up",
	vars: Solve.u64_in(0, 100_000_000),
	claim: |total| {
		pays = |person| Invoice.share(total, Solve.num(3), Solve.num(person))
		(pays(0) + pays(1) + pays(2)).eq(total)
	},
	# The name for the bill in the report.
	variable_names: ["total"],
})

## It is fair: nobody pays more than a cent more than anybody else, for any
## bill and up to fifty people.
fair = Fuzz.target_with({
	name: "any-split-is-fair",
	generator: { total: Fuzz.u64_in(0, 100_000_000), people: Fuzz.u64_in(1, 50) }.Fuzz,
	test: |{ total, people }| {
		shares = Invoice.split(total, people)
		if shares.sum() != total {
			crash "the shares add up to ${shares.sum().to_str()}, not ${total.to_str()}"
		}
		least = total // people
		if !shares.all(|share| share == least or share == least + 1) {
			crash "two people pay amounts more than a cent apart: ${Str.inspect(shares)}"
		}
		Fuzz.keep
	},
	# Fuzzing also alters the saved example directly, which can go past the
	# generator's ranges, so say here which inputs count.
	valid: |{ total, people }| total <= 100_000_000 and people >= 1 and people <= 50,
	show: Str.inspect,
	examples: [Fuzz.example({ name: "ten dollars between three", revision: "1", make: || { total: 1000, people: 3 } })],
})

## It is quick: twice the people take about twice the time.
quick = Bench.workload({
	name: "split-between-many",
	cases: [100, 200, 400, 800, 1600],
	setup: |people| people,
	run: |people| Invoice.split(99_999_999, people),
	max_growth: NLogN,
})

## Add your own checks to this list. Each keeps its own result, and
## `./main --target=any-split-is-fair run` runs one by itself.
target = Star.suite([adds_up, fair, quick])
