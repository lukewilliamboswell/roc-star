# roc-star

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/lukewilliamboswell/roc-star/badge)](https://scorecard.dev/viewer/?uri=github.com/lukewilliamboswell/roc-star)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14753/badge)](https://www.bestpractices.dev/projects/14753)

roc-star brings **continuous model validation** and performance measurement to
pure Roc code. Instead of treating formal specs, tests, fuzzers, production
traces, and benchmarks as separate artefacts that drift apart, roc-star checks
them against one shared model:

- **Prove & explore the model** — exhaustively check finite state machines
  (`Model`), prove fixed-width bit-vector properties (`Solve`, `Solve.Prop`,
  `Solve.rule`), and derive symbolic models (`Model.auto_symbolic_machine`,
  `Model.symbolic_step`).
- **Test the compiled SUT against that model** — derive fuzz generators,
  witness seeds, and domain guards from the same declaration
  (`Solve.prove_and_check_derived`, `Model.reference_machine`,
  `Fuzz.differential_target`), verify expected panics in isolated child
  processes (`Star.expect_crash!`), and check allocation ceilings and scaling
  growth (`Bench.from_model`, `Star.measure!`).
- **Validate real & external traces** — replay recorded SQLite execution traces
  (`Star.event!`) and Quint ADR-015 `.itf.json` traces (`Model.from_itf`,
  `TARGET validate`) against the same state machine.
- **Observe everything in one suite** — compose proofs, models, fuzz
  properties, trace checks, and benchmarks with `Star.spec_suite` and save
  verdicts, validation depth, failing witnesses, and performance data in one
  `roc-star-db/2` SQLite report with an embedded interactive dashboard
  (`TARGET serve`).

![roc-star suite report dashboard showing paired proof, fuzz, and profile verdicts](docs/images/suite-dashboard.png)

Use [Roc 0.1.0](https://github.com/roc-lang/roc/releases/tag/0.1.0) on
Linux x86-64 with musl, Apple Silicon macOS 11 or later, or Windows x64
(`x64mingw`). Download and
unpack the examples archive from [GitHub Releases](https://github.com/lukewilliamboswell/roc-star/releases).
Each example names its platform bundle, which Roc downloads when you build it.

## A complete example

The file below shows how one specification drives a bit-vector proof, a
derived fuzz cross-check against compiled code, an isolated crash contract,
and performance budgets inside a single `Star.spec_suite`:

```roc
app [target] { star: platform "https://github.com/lukewilliamboswell/roc-star/releases/download/<version>/<bundle>.tar.zst" }

import star.Fuzz
import star.Solve
import star.Star

## The code under test: binary-search midpoint, written once.
## Because `+`, `-`, and `//` are method calls in Roc, the exact same
## definition runs symbolically on `Solve.Uint` (for proofs) and concretely
## on compiled `U32` (for fuzzing and production).
naive = |lo, hi| (lo + hi) // 2

careful = |lo, hi| lo + (hi - lo) // 2

## 1. Prove the contract for all 2^64 U32 pairs directly in `roc test`.
##    `naive` overflows; the solver returns a concrete crashing counterexample.
##    `careful` is proved to never overflow and always stay between `lo` and `hi`.
stays_between = |middle| Solve.prove(
	{ lo: Solve.u32, hi: Solve.u32 }.Solve,
	|v| {
		mid = middle(v.lo, v.hi)
		v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
	},
)

expect stays_between(naive) == Ok(Crashes({ lo: 1, hi: 4_294_967_295 }))
expect stays_between(careful) == Ok(Proved)

## 2. Pair the proof with a derived fuzz target against compiled `U32` code.
##    `prove_and_check_derived` derives the fuzz generator, domain guard
##    (`lo <= hi`), and witness seed from `vars` — nothing drifts apart.
midpoint_pair = Solve.prove_and_check_derived({
	name: "midpoint",
	vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
	given: |v| v.lo.lte(v.hi),
	symbolic: |v| careful(v.lo, v.hi),
	claim: |v, mid| Solve.all([v.lo.lte(mid), mid.lte(v.hi)]),
	concrete: |v| careful(v.lo.value().to_u32_wrap(), v.hi.value().to_u32_wrap()).to_u64(),
})

## 3. Pin an expected crash contract in an isolated child process.
##    During `check`, `replay`, and `suite`, roc-star forks/re-execs the probe
##    so an expected panic is verified without killing the test runner.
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

## 4. Compose proof, derived cross-check, crash contract, and cost budgets
##    into one suite executable with a single SQLite report and dashboard.
target = Star.spec_suite({
	name: "midpoint-validation",
	proofs: [midpoint_pair],
	properties: [overflow_contract],
	budgets: [MaxAllocs(16)],
})
```

## Try continuous model validation

Unpack the examples archive and pick the example nearest to your problem. Its
opening comment has the commands to run and a bug to try:

| Example | What it shows |
| --- | --- |
| [csvExport](examples/csvExport/main.roc) | Fuzz your own code: every exported row must read back unchanged |
| [undoHistory](examples/undoHistory/main.roc) | Model an editor's undo and redo, and try every sequence of actions |
| [midpoint](examples/midpoint.roc) | Prove that a binary search cannot overflow, for every input |
| [dedupeContacts](examples/dedupeContacts/main.roc) | Benchmark at growing sizes, and fail when the growth is too fast |
| [filterExpression](examples/filterExpression/main.roc) | Search for the input that uses the most stack, within a budget |
| [cartTrace](examples/cartTrace/main.roc) | Check a recorded run of an app against its rules |
| [invoiceSuite](examples/invoiceSuite/main.roc) | Put a proof, a property and a benchmark in one report |

For example, to check a model and then see a whole suite in the browser:

```sh
cd examples/undoHistory
roc test main.roc

cd ../invoiceSuite
roc build --fuzz --debug main.roc
./main suite --db=report.sqlite --time=5
./main serve report.sqlite
```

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
