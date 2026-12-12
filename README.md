# roc-star

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/lukewilliamboswell/roc-star/badge)](https://scorecard.dev/viewer/?uri=github.com/lukewilliamboswell/roc-star)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14753/badge)](https://www.bestpractices.dev/projects/14753)

roc-star is a correctness and performance toolbox for pure Roc code.
You can fuzz a parser, explore the states of a protocol, prove an integer
bound or measure how a function scales. Run the checks together with
`Star.suite` to save results and failing inputs in a SQLite report.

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

## Choose a check

| Question | Guide |
| --- | --- |
| How do I find and keep a failing input? | [Write your first target](docs/getting-started.adoc) |
| Can a sequence of events break a rule? | [Model a state machine](docs/modelling.adoc) |
| Can an integer expression overflow? | [Prove an arithmetic claim](docs/solve.adoc) |
| Where does the program spend time? | [Measure and profile workloads](docs/performance.adoc) |
| Which results can I rely on in CI? | [Check coverage and read reports](docs/quality.adoc) |

The [manual](https://lukewilliamboswell.github.io/roc-star/) includes the
[API reference](https://lukewilliamboswell.github.io/roc-star/api/) and
a downloadable PDF. The [trophy case](trophy-case/README.md) records bugs
found through fuzzing.

Repository development begins in [the contributor guide](CONTRIBUTING.md), and
security reports follow [the private reporting policy](SECURITY.md). roc-star
is released under the [MIT License](LICENSE). See also [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
