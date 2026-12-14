# Trace validation: remaining work

This branch adds checking a recorded run against a `Model.Machine`:
`Model.check_trace`, `Model.trace_target`, the `TARGET validate` command, a
`trace` table in a suite's `results.sqlite`, and two chapters
(`docs/traces.adoc`, `docs/platform-observability.adoc`). The same contract is
implemented on the `trace-observatory` branches of roc-ray and
roc-native-windows, which are the other two platforms it was tried on.

Remove this file before the branch merges.

## Not yet verified

None of this ran, because `blueprint` does not run on the Windows machine the
work was done on. Run it on Linux or macOS before merging.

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
- [ ] A trace target with no declared example is `verified` in a suite with
      nothing checked.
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

## `validate`

- [ ] Print which goals each recording reached, and a summary of goals across
      the recordings of one run. It prints a count today.
- [ ] Accept several databases in one call.
- [ ] Check completeness itself. When the database has `trace_integrity`,
      report a recording that lost records or has no `run.end` as
      `incomplete`, so an accepted verdict does not depend on every query
      author selecting a `lost` column.
- [ ] Give `decode` a recording's constants once. `lost`, `detail` and
      `payloads` are repeated on every row today.
- [ ] Decode a nested JSON column straight into a record field, to replace
      flattening with `->>` and a second parse with `Model.json_text`.
- [ ] Report the `seq` of the record a rejection is about. `at` counts decoded
      events.
- [ ] A test-targets case that runs `validate` end to end. The scripts used
      for the checks so far are not in the repository.
- [ ] Decide whether a target timeout is `rejected` (as now, matching
      `replay`) or its own verdict.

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

The chapter is the contract. The three hosts were written while it was still
changing and differ in places:

- [ ] The completeness view is `trace_integrity` in the chapter and here,
      `trace_completeness` in roc-ray, and keys of `trace_meta` in
      roc-native-windows.
- [ ] Here, a relayed record's own order and time are the columns
      `worker_seq` and `worker_ns`, where the chapter puts them in the
      payload; the worker's capture has its own keys in `trace_meta`
      (`app_full_buffer`, `app_event_limit`); and no `spec.step` record is
      written although `driver` is `spec`.
- [ ] An app record's payload is the app's value in the chapter and in
      roc-ray, and `{"value": ...}` in roc-native-windows.
- [ ] `run.end` payloads, `trace_meta` keys and the names of the settings
      (detail, payloads, full buffer) differ between the hosts.
- [ ] The suites in roc-ray and roc-native-windows name this platform by a
      relative path to a checkout beside them. They need a released roc-star
      with the trace API.

## Spec runners

A platform's built-in behaviour harness is the best source of recordings, and
it is also a second driver that a host model does not have.

- [ ] roc-native-windows: spec steps inject events and poll the pump
      themselves, and simulated effects are not counted as work in hand, so
      the rule "queued work keeps the pump awake" holds vacuously in spec
      runs. Drive specs through the live path, then drop the machine's
      exemption.
- [ ] On each platform, one command that runs the specs, records them and
      validates every recording, wired into CI.
- [ ] Guidance in `docs/platform-observability.adoc` for harness authors:
      record each harness step, say in `trace_meta` what drove the run, and
      keep one run that no harness drives.

## Open decisions in the other repositories

- [ ] roc-ray: messages staged in the cycle an exit key arrives are dropped
      without reaching `update!`; the host drains PCM in a different order
      from `models/host_teardown.qnt`; only `Task.sleep!` reports
      `cancelled`.
- [ ] roc-native-windows: app events from a pure turn need a store cell and a
      mounted element. The engine (roc-signals) should let a handler's writes
      carry commands; hashing the whole executable for `app_build` costs
      about 45 ms at startup.
