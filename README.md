# roc-star

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/lukewilliamboswell/roc-star/badge)](https://scorecard.dev/viewer/?uri=github.com/lukewilliamboswell/roc-star)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14753/badge)](https://www.bestpractices.dev/projects/14753)

`roc-star` (informally `roc-*`) is a correctness and performance toolbox for
pure Roc code, built as a Roc platform. Slice pure sub-systems out of your
application, pick or combine the tools each slice needs, and keep their evidence
together in one executable and one SQLite report.

## Goals

roc-star helps Roc programmers verify correctness and performance together.

- **Correctness and performance together.** Correctness fixes can regress
  scaling, and optimizations can break invariants. roc-star keeps both in the
  same file: the correctness oracles a piece of code must satisfy and the
  workloads and budgets that measure what it costs.
- **Tools that work well together.** Each tool answers a different question
  about the same sub-system, and a result from one feeds another: a failure
  becomes a saved example, a rule checked by search can be fuzzed, and an input
  that breaks a performance budget can be profiled.
- **The toolchain you already have.** roc-star is a Roc platform. `roc build`
  turns a target or `Star.suite` into one self-contained executable; there is
  no separate fuzzer, model checker, solver, or profiler to install and learn.
- **The best experience we can provide.** Results say what was found, where,
  and what to run next, for a person or a coding agent.

## What it provides

- **Fuzz targets (`Fuzz`)** check correctness oracles over typed, generated
  inputs biased by purposeful seeds (`Fuzz.example`) and coverage-guided
  search, saving failures so they can be shown, replayed, minimized, and kept
  as source regressions.
- **Observations (`Star`)** check what a passing run actually exercised with
  campaign goals, trace rules, and allocation measurements backed by ratcheting
  baselines: a rise fails CI, while a fall passes and can be accepted to
  tighten the baseline.
- **State-machine models (`Model`)** describe a stateful component once, search
  every sequence in a small world under `roc test` (with `verify: EveryStep` by
  default and partial-order reduction spot-checking), audit spec strength with
  mutants, prove bitvector invariants with `SymbolicMachine` cross-checked
  against concrete models (`Model.cross_check*`), and fuzz the same machine
  over a large world.
- **Integer proofs (`Solve`)** prove claims about fixed-width integer
  arithmetic for every value at once, chain multi-stage proofs with
  `LemmaChain`, check vacuity and hypothesis necessity, cross-check against
  compiled Roc, and run automatic DRUP proof certification (`certify: Auto`, or
  `--certify` to force it everywhere), or return exact values that break or
  crash a claim.
- **Performance workloads, budgets, cost search, and profiling (`Bench`,
  `Target.with_budget`, `cost`, `profile`)** measure how instructions, time,
  and allocations scale against `max_growth` ceilings, fail inputs that exceed
  per-input budgets, search for worst-case inputs, and attribute CPU and
  allocation profiles to Roc functions and source lines.
- **Suites and SQLite reports (`Star.suite`, `suite`, `report`, `serve`)**
  combine any of these targets into one executable, run them in sequence, and
  store all verification and performance evidence in one shareable SQLite
  database with unified assurance summaries (`v_assurance_summary`, interactive
  footer, `--agent` reports, and a browser UI with Evidence & Trust Boundary
  strips).

Proofs and small-world searches check the claim you wrote under the model's
assumptions, not the compiler or unmodeled code. Pairing them with fuzz targets
and `Star` observations checks both the specification and the compiled program.

The platform supports Linux x86-64 with musl and Apple Silicon macOS 11 or newer.

A target builds directly into a self-contained executable:

```sh
roc build --fuzz my_target_app.roc
./my_target_app check
./my_target_app accept   # explicitly review and accept allocation observations
./my_target_app run --report-dir=.roc-star/evidence
```

For a combined correctness-and-performance `Star.suite`, build with `--debug`
and inspect the unified report:

```sh
roc build --debug my_suite.roc --output=my-suite
./my-suite suite --db=results.sqlite
./my-suite serve results.sqlite
```

For example, the core of this target generates `U64` values and checks that JSON
encoding and decoding always returns the original value.
[`examples/jsonRoundTrip.roc`](examples/jsonRoundTrip.roc) is a complete
application of this kind, and the
[first sub-system tutorial](docs/getting-started.adoc) builds a target from an
empty file and evolves it into a suite:

```roc
import star.Fuzz

test : U64 -> Fuzz.Outcome
test = |value| {
	encoded = Json.to_str(value)
	decoded : Try(U64, _)
	decoded = Json.parse(encoded)

	match decoded {
		Ok(round_tripped) if round_tripped == value => Fuzz.keep
		Ok(_) => crash "JSON round trip changed the value"
		Err(_) => crash "JSON output could not be parsed"
	}
}

target = Fuzz.target_with({
	examples: [Fuzz.example({ name: "zero", revision: "1", make: || 0 })],
	name: "json-u64-round-trip",
	generator: Fuzz.u64,
	test,
	show: |value| Str.inspect(value),
})
```

The [roc-star manual](https://lukewilliamboswell.github.io/roc-star/) starts
from first principles in [the introduction](docs/overview.adoc) and progresses
through target design, observations, state-machine models (fundamentals and
deep/symbolic models), integer proofs (fundamentals and spec quality,
`LemmaChain`, and steering), performance workloads and suite reports,
campaigns, CI evidence, release verification, and platform development.
The site also provides the
[generated API reference](https://lukewilliamboswell.github.io/roc-star/api/)
and a downloadable PDF manual.

Examples under [`examples/`](examples/) show round trips, parser
robustness, collection invariants, structured inputs, multi-target and
multi-file applications, state-machine models, integer proofs, and benchmark
workloads. Repository examples use relative paths to the local platform; for a
published platform, download the examples archive attached to that release,
whose applications name that release's platform URL. Compiler and builtin
regression targets live under [`tests/targets/`](tests/targets/). The
[trophy case](trophy-case/README.md) records bugs found through fuzzing.

Published bundles, examples archives, checksums, provenance, and release notes
live on [GitHub Releases](https://github.com/lukewilliamboswell/roc-star/releases).
Repository development begins in [the contributor guide](CONTRIBUTING.md), and
security reports follow [the private reporting policy](SECURITY.md). roc-star
is released under the [MIT License](LICENSE); bundled native software notices
live in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
