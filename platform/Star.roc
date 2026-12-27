import Target
import Telemetry

## Utilities shared by every kind of target: fuzz targets, `Model` targets and
## `Bench` workloads.
##
## [`suite`](#Star.suite) combines several targets into one executable.
## [`measure!`](#Star.measure) records the allocations of a named region, the
## allocation counters and [`expect_allocs_at_most!`](#Star.expect_allocs_at_most)
## assert allocation bounds, and [`event!`](#Star.event), [`mark!`](#Star.mark)
## and [`trace_rules!`](#Star.trace_rules) record and constrain the events of a
## run.
##
## ```roc
## target = Star.suite([
## 	Fuzz.target({ name: "decode", examples: [], test: decodes, show: Str.inspect }),
## 	Fuzz.target_with!({
## 		name: "push in place",
## 		examples: [],
## 		generator: Fuzz.list(Fuzz.u8, 64),
## 		test!: |items| {
## 			_ = Star.expect_allocs_at_most!(1, || List.append(items, 0))
## 			Fuzz.keep
## 		},
## 		show: Str.inspect,
## 	}),
## ])
## ```
Star := [].{

	## Compile several named targets into one executable. Select one with
	## `--target=NAME`; `--list-targets` lists the inventory. Members may be fuzz
	## targets, `Model` searches and fuzz targets, `Solve` queries, and `Bench`
	## workloads or scenarios. Run `TARGET suite` to execute the members in
	## series and save their evidence in a SQLite report.
	suite : List(Target) -> Target
	suite = |properties| {
		combined = Target.new_suite(properties)
		if combined.count() == 0 {
			crash "a suite needs at least one target"
		}
		var $names = Set.empty()
		for index in (0.U64).until(combined.count()) {
			member = match combined.get(index) {
				Ok(found) => found
				Err(_) => crash "Star.suite: invalid suite inventory"
			}
			name = member.name()
			if name.is_empty() {
				crash "suite target ${index.to_str()} has an empty name; every target in a suite needs a name"
			}
			if $names.contains(name) {
				crash "two suite targets are named \"${name}\"; target names in a suite must be unique"
			}
			$names = $names.insert(name)
		}
		combined
	}

	## Configuration for [`spec_suite`](#Star.spec_suite).
	SpecBundleConfig := {
		name : Str,
		proofs : List(Target) ?? [],
		models : List(Target) ?? [],
		properties : List(Target) ?? [],
		traces : List(Target) ?? [],
		benches : List(Target) ?? [],
		budgets : List(Target.Budget) ?? [],
	}

	## Combine proofs, models, properties, traces, and benches into one flat
	## suite. Nested `Targets(_)` groups (such as paired proof/check targets)
	## are flattened before pairing and budget attachment. Existing non-empty
	## `paired_target_name` links are preserved; empty ones are filled with
	## `config.name`. `config.budgets` is attached only to `Property` members.
	spec_suite : SpecBundleConfig -> Target
	spec_suite = |config| {
		combined_inputs = config.proofs
			.concat(config.models)
			.concat(config.properties)
			.concat(config.traces)
			.concat(config.benches)
		leaves = flatten_targets(combined_inputs)
		decorated = leaves.map(
			|member| {
				paired = if member.paired_target().is_empty() {
					member.with_paired_target(config.name)
				} else {
					member
				}
				if !config.budgets.is_empty() and paired.kind() == Property {
					paired.with_budget(config.budgets)
				} else {
					paired
				}
			},
		)
		Star.suite(decorated)
	}

	## Total application allocations and reallocations (`allocs + reallocs`) the
	## platform has served this process so far. Private measurement ownership
	## containers are excluded from all counters.
	##
	## Read it before and after a region of code and subtract to count that
	## region's allocations. Because `alloc_count!` counts both `roc_alloc` and
	## `roc_realloc`, `Star.alloc_count!() + Star.realloc_count!()` double-counts
	## reallocations; use [`fresh_alloc_count!`](#Star.fresh_alloc_count) for
	## `roc_alloc` alone, or [`counters!`](#Star.counters) to read every counter
	## in one call.
	##
	## The absolute value is meaningless across runs -- the counter is
	## process-wide and the fuzzer reuses the process for millions of inputs --
	## so always assert on a difference, never on the raw number.
	alloc_count! : () => U64

	## Allocations served but not yet freed.
	##
	## A region that frees everything it allocates leaves this unchanged. Use
	## it to assert that a property does not leak; see
	## [`expect_no_leaks!`](#Star.expect_no_leaks).
	live_alloc_count! : () => U64

	## `roc_realloc` calls the platform has served this process so far.
	##
	## Note that [`alloc_count!`](#Star.alloc_count) already includes
	## reallocations (`allocs + reallocs`), so adding `alloc_count!() +
	## realloc_count!()` double-counts reallocations; use
	## [`fresh_alloc_count!`](#Star.fresh_alloc_count) or
	## [`counters!`](#Star.counters) when you want fresh allocations separate
	## from reallocations. Like [`alloc_count!`](#Star.alloc_count), this
	## counter is process-wide and never reset, so only a difference across a
	## region is meaningful.
	realloc_count! : () => U64

	## `roc_dealloc` calls the platform has served this process so far.
	##
	## A reallocation frees the block it replaces without counting a
	## deallocation. Only a difference across a region is meaningful.
	dealloc_count! : () => U64

	## Bytes requested from the platform's allocator this process so far.
	##
	## An allocation adds its requested length and a reallocation adds the full
	## new length it asks for, whether it grows or shrinks the block. A
	## deallocation adds nothing, and a zero-length request adds zero. This is
	## allocator traffic: it is not the heap still in use, the process's
	## resident memory, or the bytes a reallocation copies. A request the
	## allocator cannot serve ends the process, so every request a completed
	## region made is counted. Arithmetic overflow fails explicitly rather than
	## wrapping or saturating. Only a difference across a region is meaningful.
	requested_bytes! : () => U64

	## Snapshot of process-wide allocator counters.
	##
	## `allocs` counts `roc_alloc` calls alone (matching `Stats.allocs` and
	## [`fresh_alloc_count!`](#Star.fresh_alloc_count)), while `reallocs`,
	## `deallocs`, `live_allocs`, and `requested_bytes` match
	## [`realloc_count!`](#Star.realloc_count),
	## [`dealloc_count!`](#Star.dealloc_count),
	## [`live_alloc_count!`](#Star.live_alloc_count), and
	## [`requested_bytes!`](#Star.requested_bytes).
	Counters : { allocs : U64, reallocs : U64, deallocs : U64, live_allocs : U64, requested_bytes : U64 }

	## Read all process-wide allocator counters in one call.
	##
	## Like the individual counter queries, private measurement ownership
	## containers are excluded and only differences across a region are
	## meaningful.
	counters! : () => Counters

	## Fresh `roc_alloc` calls the platform has served this process so far,
	## excluding `roc_realloc` (matching `Stats.allocs`).
	##
	## Unlike [`alloc_count!`](#Star.alloc_count), this does not include
	## reallocations. Only a difference across a region is meaningful.
	fresh_alloc_count! : () => U64
	fresh_alloc_count! = || Star.counters!().allocs

	## Compiler lowering and optimization policy reported by the host at runtime.
	LoweringMode : [LssSpeed, LssDev, BoxySpeed, BoxyDev]

	## Return the active lowering policy configured by `--policy` or
	## `ROC_STAR_POLICY` (defaulting to `LssSpeed`). Because the value comes from
	## the host at runtime, branching on it avoids `unconditional condition`
	## compiler warnings.
	lowering_policy! : () => LoweringMode

	## Inclusive allocator observations for one named region. Only Roc allocator
	## hooks count; private measurement containers and host bookkeeping are
	## excluded. Peaks include
	## entry-live memory and the actual old/new overlap during reallocations.
	Stats : { allocs : U64, reallocs : U64, deallocs : U64, requested_bytes : U64, entry_live_allocs : U64, entry_live_bytes : U64, exit_live_allocs : U64, exit_live_bytes : U64, peak_live_bytes : U64 }

	## Native scope engine entry point. Prefer start_measure! or measure!.
	scope_start! : Str => U64

	## Native scope engine completion. Invalid or out-of-order scopes fail.
	scope_finish! : U64 => Stats

	## Internal ownership fence preparation. The following return container is
	## platform bookkeeping and is excluded from every allocation observation.
	prepare_return_box! : () => {}

	## Complete a region while the opaque return container owns every returned
	## value. Transfers that container back unchanged; applications use measure!.
	scope_finish_return! : U64, Box(a) => { value : Box(a), stats : Stats }

	## An open named measurement and logical trace region. Finish exactly once.
	Measurement := { id : U64 }.{

		## Complete this measurement, retaining values alive at this boundary.
		finish! : Measurement => Stats
		finish! = |measurement| Star.scope_finish!(measurement.id)
	}

	## Start a manual window using the same engine as measure!.
	start_measure! : Str => Measurement
	start_measure! = |label| Measurement.{ id: Star.scope_start!(label) }

	## Run body! once and automatically record its named allocation statistics.
	## Nested windows are inclusive; the returned value is alive at the boundary.
	measure! : Str, (() => a) => { value : a, stats : Stats }
	measure! = |label, body!| {
		measurement = Star.start_measure!(label)
		value = body!()
		# Opaque host ownership keeps every part of the return alive through
		# finish, including fields the caller discards. The container is marked
		# bookkeeping in every enclosing scope and in the allocator counters.
		Star.prepare_return_box!()
		finished = Star.scope_finish_return!(measurement.id, Box.box(value))
		{ value: Box.unbox(finished.value), stats: finished.stats }
	}

	## Record a direct event in the current logical trace region. An event
	## named after a goal the target declares with `with_goals` also reaches
	## that goal for this input; see [`Target.with_goals`](#Target.with_goals).
	mark! : Str => {}

	## Record a direct event that carries a value, in the current logical
	## trace region. Trace rules and goals see it as they see a
	## [`mark!`](#Star.mark) of the same name.
	##
	## ```roc
	## Star.event!("reserved", { transfer: id, account: from, amount: amount })
	## ```
	##
	## `value` is any value Roc can encode by its type: a record, a tag
	## union, a list, a string or a number. In a suite, the recording of a
	## declared example or of a failing input keeps the event in the report's
	## `trace` table: `scope` is `app`, `phase` is `point`, `name` is `name`,
	## and `payload` is the encoded value, the value itself and not a wrapper
	## around it. The row also has the event's number in the app's own order
	## and its time, both taken here, when the app makes the event. The
	## report's `trace_meta` names the encoding under `payload_encoding`.
	##
	## One input keeps its first 1,024 events and 262,144 bytes of values. A
	## value over 4,096 bytes is replaced by its length and SHA-256,
	## `{"len":n,"hash":"..."}`. Events after either limit are counted and
	## reported as a gap, never dropped in silence, and rules and goals still
	## see every one.
	event! : Str, a => {} where [a.Json.Encodable([])]
	event! = |name, value| {
		# The encoding is the platform's choice and no part of this
		# signature's meaning. It is JSON for now. CBOR, with the roc-cbor
		# package, is the intended choice once the compiler bug that affects
		# that package is fixed.
		Star.event_encoded!(name, Json.to_str(value).to_utf8())
	}

	## The hosted half of [`event!`](#Star.event): `encoded` is the value in
	## the platform's encoding. Bytes that are not one value in that encoding
	## fail the input.
	event_encoded! : Str, List(U8) => {}

	## Require both named events and every first occurrence before every second.
	## Register before any direct event or completed child region occurs.
	before! : Str, Str => {}

	## Require exactly count occurrences in the current region. Register first.
	count! : Str, U64 => {}

	## Forbid an event in the current region. Register before events begin.
	forbidden! : Str => {}

	## A source-declared rule over direct marks and completed child regions.
	TraceRule := [Before(Str, Str), Count(Str, U64), Forbidden(Str)]

	## Register all rules before emitting events. Validation is independent of
	## the bounded diagnostic trace, so truncation cannot hide a violation.
	trace_rules! : List(TraceRule) => {}
	trace_rules! = |rules| {
		for rule in rules {
			match rule {
				Before(first, second) => Star.before!(first, second)
				Count(event, count) => Star.count!(event, count)
				Forbidden(event) => Star.forbidden!(event)
			}
		}
	}

	## Crash unless `body!` performs at most `limit` allocations.
	##
	## This is the allocation analogue of a property assertion: it turns a
	## silent performance regression, such as a builtin that stops mutating a
	## uniquely owned value in place, into a target failure.
	expect_allocs_at_most! : U64, (() => a) => a
	expect_allocs_at_most! = |limit, body!| {
		before = Star.alloc_count!()
		value = body!()
		allocations = Star.alloc_count!() - before
		if allocations > limit {
			Telemetry.failed_check!("Star.expect_allocs_at_most!")
			crash "expected at most ${limit.to_str()} allocations, but ${allocations.to_str()} were performed"
		}
		value
	}

	## Crash unless `body!` performs at least `limit` allocations.
	##
	## This is useful for copy-on-write invariants: an operation on shared
	## storage must allocate rather than mutate an alias in place.
	expect_allocs_at_least! : U64, (() => a) => a
	expect_allocs_at_least! = |limit, body!| {
		before = Star.alloc_count!()
		value = body!()
		allocations = Star.alloc_count!() - before
		if allocations < limit {
			Telemetry.failed_check!("Star.expect_allocs_at_least!")
			crash "expected at least ${limit.to_str()} allocations, but ${allocations.to_str()} were performed"
		}
		value
	}

	## Crash unless `body!` frees everything it allocated.
	##
	## The result is dropped before the balance is read, so a value that is
	## still alive does not read as a leak.
	expect_no_leaks! : (() => a) => {}
	expect_no_leaks! = |body!| {
		before = Star.live_alloc_count!()
		_ = body!()
		after = Star.live_alloc_count!()
		if after > before {
			Telemetry.failed_check!("Star leak check")
			crash "expected no leaked allocations, but ${(after - before).to_str()} were still outstanding"
		}
		{}
	}

	## Run `body!`, crash if `live_alloc_count!` increased while `value` is
	## still live, and return `value`.
	##
	## Because `value` remains live across the post-call check, use
	## `check_no_leaks!` for bodies returning scalars or `{}`. Bodies that
	## return heap-allocated values intended to be freed before checking must
	## use [`expect_no_leaks!`](#Star.expect_no_leaks), which drops the result
	## first.
	check_no_leaks! : (() => a) => a
	check_no_leaks! = |body!| {
		before = Star.live_alloc_count!()
		value = body!()
		after = Star.live_alloc_count!()
		if after > before {
			Telemetry.failed_check!("Star leak check")
			crash "expected no leaked allocations, but ${(after - before).to_str()} were still outstanding"
		}
		value
	}

	## Low-level host hook for crash-contract isolation (`0` run here, `1` matched,
	## `2` did not crash, `3` wrong message, `4` timed out, `5` signaled,
	## `6` skipped in libFuzzer `explore`). Prefer the `expect_crash*` wrappers.
	crash_probe_enter! : Str, Str => U8

	## Called inside a probe child when `body!` returns normally (`_exit(88)`).
	## Outside a probe child, fails the run loudly.
	crash_probe_did_not_crash! : Str, Str => {}

	## Outcome reported by [`expect_crash_report!`](#Star.expect_crash_report) for
	## a supervised crash-contract probe.
	CrashContractOutcome : [CrashedMatched, CrashedWrongMessage, DidNotCrash, TimedOut, Signaled, SkippedInExplore]

	## Structured result returned by
	## [`expect_crash_report!`](#Star.expect_crash_report), naming the probe
	## `tag`, expected `roc_crashed` substring, and observed `outcome`.
	CrashContractReport : { tag : Str, expected : Str, outcome : CrashContractOutcome }

	## Run `body!` in an isolated child during `check`, `replay`, or `suite` and
	## check that `roc_crashed` contains `expected_substr` (empty matches any
	## `roc_crashed`). Returns `SkippedInExplore` during libFuzzer `explore`.
	expect_crash_report! : Str, Str, (() => a) => CrashContractReport
	expect_crash_report! = |tag, expected_substr, body!|
		match Star.crash_probe_enter!(tag, expected_substr) {
			0 => {
				_ = body!()
				Star.crash_probe_did_not_crash!(tag, expected_substr)
				{ tag, expected: expected_substr, outcome: DidNotCrash }
			}
			1 => { tag, expected: expected_substr, outcome: CrashedMatched }
			2 => { tag, expected: expected_substr, outcome: DidNotCrash }
			3 => { tag, expected: expected_substr, outcome: CrashedWrongMessage }
			4 => { tag, expected: expected_substr, outcome: TimedOut }
			5 => { tag, expected: expected_substr, outcome: Signaled }
			6 => { tag, expected: expected_substr, outcome: SkippedInExplore }
			other => crash "crash_probe_enter! returned invalid status ${other.to_str()}"
		}

	## Crash the parent unless `body!` calls `roc_crashed` containing
	## `expected_substr`. No-op in `explore` unless `--require-crash-probes`.
	expect_crash_matching! : Str, Str, (() => a) => {}
	expect_crash_matching! = |tag, expected_substr, body!| {
		report = Star.expect_crash_report!(tag, expected_substr, body!)
		match report.outcome {
			CrashedMatched | SkippedInExplore => {}
			CrashedWrongMessage => crash "crash contract \"${tag}\" crashed with wrong message (expected substring \"${expected_substr}\")"
			DidNotCrash => crash "crash contract \"${tag}\" did not crash"
			TimedOut => crash "crash contract \"${tag}\" timed out before crashing"
			Signaled => crash "crash contract \"${tag}\" died from an OS signal instead of roc_crashed"
		}
	}

	## Crash the parent unless `body!` calls `roc_crashed` with any message.
	expect_crash! : Str, (() => a) => {}
	expect_crash! = |tag, body!| Star.expect_crash_matching!(tag, "", body!)
}

expect {
	outcomes : List(CrashContractOutcome)
	outcomes = [CrashedMatched, CrashedWrongMessage, DidNotCrash, TimedOut, Signaled, SkippedInExplore]
	outcomes.len() == 6 and CrashedMatched != DidNotCrash and TimedOut != Signaled
}

flatten_targets : List(Target) -> List(Target)
flatten_targets = |items| {
	var $out = []
	for item in items {
		$out = $out.concat(unwrap_target(item))
	}
	$out
}

unwrap_target : Target -> List(Target)
unwrap_target = |t| {
	count = t.count()
	if count == 0 {
		[]
	} else if count == 1 {
		child = match t.get(0) {
			Ok(found) => found
			Err(_) => crash "Star.spec_suite: invalid target inventory"
		}
		if child.count() == 1 {
			[child]
		} else {
			unwrap_target(child)
		}
	} else {
		var $out = []
		var $i = 0.U64
		while $i < count {
			child = match t.get($i) {
				Ok(found) => found
				Err(_) => crash "Star.spec_suite: invalid target inventory"
			}
			$out = $out.concat(unwrap_target(child))
			$i = $i + 1
		}
		$out
	}
}

expect {
	modes : List(LoweringMode)
	modes = [LssSpeed, LssDev, BoxySpeed, BoxyDev]
	modes.len() == 4 and LssSpeed != LssDev and BoxySpeed != BoxyDev
}

expect {
	c : Counters
	c = { allocs: 3, reallocs: 1, deallocs: 2, live_allocs: 1, requested_bytes: 64 }
	c.allocs + c.reallocs == 4 and c.live_allocs == 1 and c.deallocs == 2 and c.requested_bytes == 64
}
