# roc-star

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/lukewilliamboswell/roc-star/badge)](https://scorecard.dev/viewer/?uri=github.com/lukewilliamboswell/roc-star)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14753/badge)](https://www.bestpractices.dev/projects/14753)

roc-star is a Roc platform for **[continuous model validation](docs/overview.adoc)**.
Write down the rules for a pure Roc module and check them each time the code
changes. You can explore a state machine, prove an arithmetic property, fuzz
the compiled code and replay recorded events against the same model.

A suite saves the results and performance measurements in one SQLite file.
Open it in the dashboard to see what each check covered, get the command to
replay a failure or find where the code spent its time.

![The midpoint suite in roc-star. The proof passed, the compiled code passed its fuzz check and the profile has a timing caveat.](docs/images/suite-dashboard.png)

## Prove a rule and test the compiled code

A binary search needs a midpoint between `lo` and `hi`. The obvious formula,
`(lo + hi) // 2`, overflows a `U32` when `lo` is 1 and `hi` is 4,294,967,295.

The [midpoint example](examples/midpoint.roc) adds half the distance to
`lo` instead. The same `middle` function runs on symbolic numbers in the
proof and on ordinary `U32` values in the compiled program.

```roc
import star.Solve

middle = |lo, hi| lo + (hi - lo) // 2

range : Solve.Vars({ lo : Solve.Uint, hi : Solve.Uint })
range = { lo: Solve.u32, hi: Solve.u32 }.Solve

in_order = |{ lo, hi }| lo.lte(hi)

inside = |{ lo, hi }, mid| Solve.all([lo.lte(mid), mid.lte(hi)])

expect match Solve.prove(range, |v| in_order(v).implies(inside(v, middle(v.lo, v.hi)))) {
	Ok(Proved) => Bool.True
	other => crash Str.inspect(other)
}

target = Solve.prove_and_check_derived({
	name: "midpoint",
	vars: range,
	given: in_order,
	symbolic: |v| middle(v.lo, v.hi),
	claim: inside,
	concrete: |v| middle(v.lo.value().to_u32_wrap(), v.hi.value().to_u32_wrap()).to_u64(),
})
```

`roc test` checks that the rule holds for every ordered pair of `U32` values.
`Solve.prove_and_check_derived` also gives the fuzzer the input ranges and
the `lo <= hi` condition. It compares the compiled result with the symbolic
one on the inputs it tries.

## Run the example

Install [Roc 0.1.0](https://github.com/roc-lang/roc/releases/tag/0.1.0) on
Linux x86-64 with musl, Apple Silicon macOS 11 or later, or Windows x64
(`x64mingw`). Unpack the [examples archive](https://github.com/lukewilliamboswell/roc-star/releases)
and run these commands from its root. Roc downloads the platform on first use.

```sh
cd examples
roc test midpoint.roc
roc build --fuzz --debug midpoint.roc
./midpoint suite --db=report.sqlite --time=5
./midpoint serve report.sqlite
```

In the dashboard, open **midpoint-proof** to see whether the proof was
independently checked. Select the **Fuzz** row to see how many inputs met
the condition. The **Profile** row says **Measured with limits** because
`--fuzz` adds overhead. For timing, [build with `--debug` alone](docs/suite-and-telemetry.adoc).

To see the solver find the overflow, stop the server with Ctrl-C, change
`middle` to `|lo, hi| (lo + hi) // 2` and run `roc test midpoint.roc` again.
The failing test prints the pair that breaks the rule.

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
