# Trace validation: remaining work

This branch adds checking a recorded run against a `Model.Machine`:
`Model.check_recording`, `Model.trace_target`, the `TARGET validate` command,
`Star.event!`, a `trace` table in a suite's `results.sqlite`, and two chapters
(`docs/traces.adoc`, `docs/platform-observability.adoc`). The same contract is
implemented on the `trace-observatory` branches of roc-ray and
roc-native-windows, which are the other two platforms it was tried on.

Remove this file before the branch merges.

## Not yet verified

None of this ran. The work was done on Windows, and `Blueprint.roc` declares
only Linux and macOS systems, so `blueprint run` stops there with "target
x86_64-windows is not declared by the project". Run it on Linux or macOS
before merging.

- [ ] `blueprint run check`, including the docs build and the API audit. Both
      chapters and the edits to `campaigns.adoc` and `quality.adoc` have never
      been rendered.
- [ ] `blueprint run test-targets`. The cases `modelTraceRule`,
      `modelSharedRules`, `jobTrace`, `cartTrace` and `suiteTrace` were driven
      stage by stage by hand, on Windows. There, `--list-targets` ends its
      lines with CR LF, which the driver's exact comparison would refuse.
- [ ] `blueprint run check-glue`. `src/roc_platform_abi.zig` was regenerated
      with `roc glue` and the `ZigGlue.roc` of the Roc 0.1.0 source archive.
- [ ] The POSIX host. `src/suite_trace.zig`, `src/trace_validate.zig` and the
      supervisor changes were built and tested on Windows only. The suite
      member machine (`tests/trace/SuiteStream.roc`) models POSIX draining
      from the source and has no POSIX recording to check.
- [ ] `scripts/check_all.roc` and `.github/workflows/ci.yml` were edited and
      not run.
- [ ] The supply-chain check, which may have a view on the new trophy-case
      entry and on the skip notes of the trace cases in `tests/targets.json`.
- [ ] The cost of an event on Linux. Each kept event reads the monotonic
      clock inside the measured region, which may show in retired
      instructions.

## roc-star as a host

- [ ] A recording of a mutants member. None was made.
- [ ] Write frame records inside the frame's own ingest transaction. Each
      record is its own commit today (about 48 µs against 3 µs batched).
- [ ] A trace target's member is kind `fuzz` in `targets`, with an `info`
      note `trace_target` and `"input":"recording"` on its `member` record.
      A kind of its own needs the report's views and the embedded report
      app to learn it.
- [ ] The supervisor never writes the `crash` ending: a supervisor that dies
      leaves a recording without `run.end`.

## roc-star for app authors

- [ ] Events of inputs other than declared examples and findings. A campaign
      runs about a million inputs a second, so its events are not recorded,
      and one input keeps its first 1,024 events and 262,144 bytes of
      values; `app.gap` counts the rest.
- [ ] The targets driver has no way to say a case has no fuzz stage. The
      trace cases in `tests/targets.json` use `skip_fuzz` with a note whose
      `issue` is a link to the guide, and a suite that mixes trace targets
      with properties could not be registered at all.
- [ ] Declare the query in the target, so `validate DATABASE` needs no
      `--query-file` (an ABI change).

## `validate` and the model API

- [ ] Report the `seq` of the record a rejection is about. `at` counts decoded
      events.
- [ ] A test-targets case that runs `validate` end to end. The scripts used
      for the checks so far are not in the repository.
- [ ] Decide whether a target timeout is `rejected` (as now, matching
      `replay`) or its own verdict.
- [ ] A way to read an accepted verdict's goals without its whole final
      state. `tests/trace` has a local helper, because a 20-field state with
      timing-dependent fields makes whole-verdict expects brittle.
- [ ] A public way to build a recording, or to check typed rows, in a test.
      Tests and fixtures write the header as text today, so a change to the
      header touches each of them and their seeds in `tests/targets.json`.
- [ ] `Model.map_rows` numbers rows in the list it is given, which is wrong
      after a decoder filters rows.
- [ ] `needs` cannot say that a key must be present with any value, or "at
      least this version", and it is per machine: a rule that needs payloads
      in a machine that otherwise does not passes unchecked on a run that
      kept none.
- [ ] An incomplete recording is not checked at all. When only the end is
      missing and nothing was lost, a broken `always` rule in the prefix is
      still a finding; the suites on roc-native-windows used that to say what
      a killed run was doing. Keep the verdict `incomplete` and report it.
- [ ] `show` prints an accepted recording's goals and not its final state, so
      pinning a whole `Accepted` verdict means finding the state by hand.
- [ ] Pinning is manual: run `validate` with a fresh report directory and copy
      the saved file out. A suite that imports a recording it does not have
      yet cannot be built to make it. A `--save-as=FILE`, or a command that
      saves a suite's examples again, would cover both. Each pin also carries
      `app_build`, so a rebuild changes every file's first line.
- [ ] `check` is `inconclusive` while any goal is reached by no example, and
      nothing says a goal is expected from the search only, so a host suite
      whose recordings miss one goal cannot gate CI with `check`.
- [ ] `report.json` is what roc-native-windows' command reads
      (`recordings[].verdict`, `rows`, `path`, `messages`, `goals.inventory`).
      Document it and say what is stable. Exit status 1 covers rejected,
      incomplete and unreadable alike.
- [ ] `validate` prints `1 rows`.
- [ ] A recording's integrity is the database's own account. A recorder that
      miscounts, an `--integrity` query that states it by hand, and a saved
      file whose values were edited are not caught. `Model.check_trace` checks
      events only and stays public for hand-written event lists.

## Roc compiler

- [ ] [roc#13911](https://github.com/roc-lang/roc/issues/13911): a shared
      top-level list of closures calls the wrong closure under lambda-set
      specialization. `Model` takes each rule's test through a `Box` as a
      workaround, which covers rule tests only: `step`, `enabled`, `allows`,
      `finished` and `decode` are not covered. Remove the workaround and its
      note when the fix is released.
- [ ] Not reported yet: `Json.to_str({ field })`, a one-field record written
      with field shorthand, encodes as the bare value, and so does roc-cbor's
      `Cbor.encode({ field })`; `roc check` does not
      finish on `spin = |n| if (n == 0) spin(1) else spin(n + 1)`.
- [ ] Use CBOR once the compiler bug that affects
      [roc-cbor](https://github.com/lukewilliamboswell/roc-cbor) is fixed. A
      trace target that read wide rows through its derived parsers did not
      build: the three-target suite ran out of memory, and one target alone
      passed 10 GB. Until then JSON is used in three places, each behind an
      interface that names no format, so the change touches no suite and no
      app:
      * the rows `validate` gives a target. CBOR carries SQL's types exactly:
        bytes, every 64-bit integer, and non-finite floats. A tested writer
        for the host is in the history of `src/trace_validate.zig`;
      * the values `Star.event!` records;
      * the values an app records on roc-ray and roc-native-windows.

## One contract on three platforms

The chapter is the contract. All three hosts now use its names:
`trace_integrity`, the `trace_meta` keys, the `run.end` payload, an app
payload that is the app's value, and `driver` with `spec.step` records.
What still differs:

- [ ] Here, the worker's capture has its own keys in `trace_meta`
      (`app_full_buffer`, `app_event_limit`), and no `spec.step` record is
      written although `driver` is `spec`.
- [ ] roc-native-windows has two detail dials, and stubs that answer at once
      are not marked as a spec's answers. roc-ray never writes the
      `interrupted` ending and hashes an effect's app-supplied values as one
      object.
- [ ] `payload_encoding` is one key, and the chapter lets a host's records
      and an app's use different encodings.
- [ ] The suites in roc-ray and roc-native-windows name this platform by a
      path to a checkout beside them. They need a released roc-star with the
      trace API, and so does CI on both: each has one command that runs its
      specs, records them and validates every recording, and neither runs it
      in CI yet.

## Open decisions in the other repositories

- [ ] roc-ray: a scripted exit key enters by the virtual keyboard, so the loop
      stops before `update!` and the messages staged in that cycle are
      dropped; a hardware key stops between cycles and drops nothing. The host
      drains PCM in a different order from `models/host_teardown.qnt`.
- [ ] roc-native-windows: `Trace.event` from a pure turn needs `Engine.emit`,
      which is a draft pull request in roc-signals
      ([#336](https://github.com/lukewilliamboswell/roc-signals/pull/336));
      the platform names that engine by a local path until it is released. A
      page crash panics in a thread-local destructor, which predates this
      work.
