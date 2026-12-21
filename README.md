# roc-star

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/lukewilliamboswell/roc-star/badge)](https://scorecard.dev/viewer/?uri=github.com/lukewilliamboswell/roc-star)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14753/badge)](https://www.bestpractices.dev/projects/14753)

roc-star brings continuous model validation and performance measurement to pure
Roc code. Check abstract state machines and integer proofs in a small world,
run compiled code against those same rules with fuzzing and benchmarks, and
validate recorded runs against your model. Run everything together in one
`Star.suite` to save verdicts, validation depth, and failing witnesses in one
`roc-star-db/2` SQLite report.

Use [Roc 0.1.0](https://github.com/roc-lang/roc/releases/tag/0.1.0) on
Linux x86-64 with musl, Apple Silicon macOS 11 or later, or Windows x64
(`x64mingw`). Download and
unpack the examples archive from [GitHub Releases](https://github.com/lukewilliamboswell/roc-star/releases).
Each example names its platform bundle, which Roc downloads when you build it.

## Try a JSON round trip

From the extracted directory, build the [JSON example](examples/jsonRoundTrip.roc)
and run its saved cases.

```sh
roc build --fuzz examples/jsonRoundTrip.roc --output=json-round-trip
./json-round-trip check
```

The target encodes a `U64` as JSON and checks that decoding returns the
original number. A successful check exits with status zero. Run
`./json-round-trip run --time=60` to search for another input that breaks
the rule.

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
is released under the [MIT License](LICENSE). See also [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
