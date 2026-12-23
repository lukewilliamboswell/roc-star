# roc-star

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/lukewilliamboswell/roc-star/badge)](https://scorecard.dev/viewer/?uri=github.com/lukewilliamboswell/roc-star)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14753/badge)](https://www.bestpractices.dev/projects/14753)

roc-star checks pure Roc code. Write a rule, test it on compiled code with a
fuzzer, and keep any input that breaks it. A suite can also prove arithmetic
claims, explore state machines, check recorded runs and measure performance.
Each check has its own result in a SQLite report.

## Run a suite and read the results

Suppose three people split a $10 bill. Rounding each share down loses a cent.
The [invoice example](examples/invoiceSuite/main.roc) checks that the shares
add up and that the largest and smallest shares differ by at most one cent.

Install [Roc 0.1.0](https://github.com/roc-lang/roc/releases/tag/0.1.0) on
Linux x86-64 with musl, Apple Silicon macOS 11 or later, or Windows x64
(`x64mingw`). Unpack the [examples archive](https://github.com/lukewilliamboswell/roc-star/releases)
and run these commands from its root. Roc downloads the platform on the first build.

```sh
cd examples/invoiceSuite
roc build --fuzz --debug main.roc
./main suite --db=report.sqlite --time=5
./main serve report.sqlite
```

Open **three-shares-add-up** in the browser. The proof covers every bill
from zero to 100 million cents split three ways. **any-split-is-fair** runs
the compiled code for groups of up to 50. Its result covers only the inputs
it kept. Check how many it tried and whether it rejected any.

To see the failure, stop the server with Ctrl-C and try the edit at the top
of `main.roc`. Build again and run `./main suite --db=bug.sqlite --time=5`.
The proof and the fuzz test both catch the rounding error. Run
`./main serve bug.sqlite` and open the failed property to see the input and
the command to replay it. Keep both databases so you can compare the runs.

The benchmark in this run includes the overhead of `--fuzz`. For timing,
rebuild with `--debug` alone. See [build modes and reports](docs/suite-and-telemetry.adoc).

![Suite dashboard showing proof, fuzz and profile results](docs/images/suite-dashboard.png)

## Start with your own code

Follow the [stack walkthrough](docs/getting-started.adoc) to write a property,
require a case that matters, and save a failing input as a regression test.
For another task, pick an example and follow the instructions at the top of its file.

| Example | What it shows |
| --- | --- |
| [csvExport](examples/csvExport/main.roc) | Check that every exported row reads back unchanged |
| [undoHistory](examples/undoHistory/main.roc) | Explore a small editor model, then fuzz longer undo and redo sessions |
| [midpoint](examples/midpoint.roc) | Prove the midpoint stays in range for every ordered pair of `U32` bounds |
| [dedupeContacts](examples/dedupeContacts/main.roc) | Check how the cost of removing duplicate contacts grows with the input |
| [filterExpression](examples/filterExpression/main.roc) | Search for the input that uses the most stack, within a budget |
| [cartTrace](examples/cartTrace/main.roc) | Check a recorded run of an app against its rules |
| [invoiceSuite](examples/invoiceSuite/main.roc) | Put a proof, a property and a benchmark in one report |

<details>
<summary>Pair a proof with a fuzz test and an expected crash</summary>

The [midpoint example](examples/midpoint.roc) checks a binary search formula.
This version also checks the original overflow in isolation and sets an
allocation limit. To run it, copy the platform URL from the example in your
downloaded archive into the first line below.

```roc
app [target] { star: platform "https://github.com/lukewilliamboswell/roc-star/releases/download/<version>/<bundle>.tar.zst" }

import star.Fuzz
import star.Solve
import star.Star

## Roc calls methods for arithmetic. Both definitions work on symbolic
## numbers in the proof and on U32 in the compiled program.
naive = |lo, hi| (lo + hi) // 2

careful = |lo, hi| lo + (hi - lo) // 2

## For every ordered pair of U32 values, the midpoint must lie in range.
## The first formula can overflow. The solver gives a pair that shows why.
stays_between = |middle| Solve.prove(
	{ lo: Solve.u32, hi: Solve.u32 }.Solve,
	|v| {
		mid = middle(v.lo, v.hi)
		v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
	},
)

expect stays_between(naive) == Ok(Crashes({ lo: 1, hi: 4_294_967_295 }))
expect stays_between(careful) == Ok(Proved)

## Check the compiled formula against the symbolic one. The property
## uses the same variables and skips pairs where lo exceeds hi.
midpoint_pair = Solve.prove_and_check_derived({
	name: "midpoint",
	vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
	given: |v| v.lo.lte(v.hi),
	symbolic: |v| careful(v.lo, v.hi),
	claim: |v, mid| Solve.all([v.lo.lte(mid), mid.lte(v.hi)]),
	concrete: |v| careful(v.lo.value().to_u32_wrap(), v.hi.value().to_u32_wrap()).to_u64(),
})

## Run the overflowing formula in a child process. The check fails if
## the formula returns normally for a pair whose sum overflows.
overflow_contract = Fuzz.target_with!({
	name: "naive-overflows",
	generator: { lo: Fuzz.u32, hi: Fuzz.u32 }.Fuzz,
	examples: [Fuzz.example({ name: "max-u32", revision: "1", make: || { lo: 1, hi: U32.highest } })],
	test!: |{ lo, hi }| {
		if lo.plus_overflows(hi) {
			Star.expect_crash!(
				"naive-overflow",
				|| {
					_ = naive(lo, hi)
					{}
				},
			)
		}
		Fuzz.keep
	},
	show: Str.inspect,
})

## Run the checks together and limit each property to 16 allocations.
target = Star.spec_suite({
	name: "midpoint-validation",
	proofs: [midpoint_pair],
	properties: [overflow_contract],
	budgets: [MaxAllocs(16)],
})
```

</details>

## Choose a task

| Question | Guide |
| --- | --- |
| How do models, fuzzing, proofs, and recordings fit together? | [Continuous model validation](docs/overview.adoc) |
| How do I validate my first module and inspect a suite report? | [Validate your first sub-system](docs/getting-started.adoc) |
| Can a sequence of events break a stateful rule? | [Model a stateful component](docs/modelling.adoc) |
| Does a recorded run match my model (and its cost bounds)? | [Check recorded runs against a model](docs/traces.adoc) |
| How do I design oracles, typed generators, and seeds? | [Design effective targets](docs/target-design.adoc) |
| How do I check goals, trace rules, and allocation ratchets? | [Check what passing does not show](docs/observations.adoc) |
| Can a fixed-width integer expression overflow or mislead? | [Prove facts about integer arithmetic](docs/solve.adoc) |
| Where does the program spend time, memory, or scaling headroom? | [Measure and profile performance](docs/performance.adoc) |
| How do I combine targets, pick build modes, and query SQLite? | [Suites, build modes, and the SQLite observatory](docs/suite-and-telemetry.adoc) |
| Which results can I gate on in CI? | [Run continuous validation in CI](docs/quality.adoc) |

The [manual](https://lukewilliamboswell.github.io/roc-star/) includes the
[API reference](https://lukewilliamboswell.github.io/roc-star/api/) and
a downloadable PDF. The [trophy case](trophy-case/README.md) records bugs
found through fuzzing.

Repository development begins in [the contributor guide](CONTRIBUTING.md), and
security reports follow [the private reporting policy](SECURITY.md). roc-star
is released under the [MIT License](LICENSE). See also the notices for
the software in it: [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) and
[DASHBOARD_LICENSES.md](DASHBOARD_LICENSES.md).
