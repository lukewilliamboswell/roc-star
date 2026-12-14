app [target] { star: platform "../../platform/main.roc" }

# roc-star's own recording, checked: the `trace` table a suite run writes
# into its report database, against machines for the supervisor and for an
# app's events and their values.
#
#     roc test main.roc
#     roc build --fuzz main.roc --output=trace
#     ./trace validate results.sqlite --query-file=queries/members.sql --target=suite-member-stream
#     ./trace validate results.sqlite --query-file=queries/run.sql --target=suite-run
#     ./trace validate ledger.sqlite --query-file=queries/app_events.sql --target=transfer-order
#
# Each file under `recordings/` is one recording as `validate` saved it for
# a target. The `member-`, `run-` and transfer files come from suites of
# real targets. The `fixture-` files come from the same supervisor running
# `tests/native/suite_worker_fixture.zig`, a worker that misbehaves on
# request. Each machine says what it needs of a recording beside its
# `config`.

import star.Fuzz
import star.Model
import star.Star
import SuiteStream
import SuiteRun
import TransferOrder
import "recordings/member-solve.recording" as member_solve : List(U8)
import "recordings/member-profile.recording" as member_profile : List(U8)
import "recordings/member-finding.recording" as member_finding : List(U8)
import "recordings/member-deadline.recording" as member_deadline : List(U8)
import "recordings/member-crash.recording" as member_crash : List(U8)
import "recordings/member-interrupted.recording" as member_interrupted : List(U8)
import "recordings/member-trace.recording" as member_trace : List(U8)
import "recordings/member-killed.recording" as member_killed : List(U8)
import "recordings/member-members-level.recording" as member_members_level : List(U8)
import "recordings/fixture-unknown-claim.recording" as fixture_unknown_claim : List(U8)
import "recordings/fixture-truncated.recording" as fixture_truncated : List(U8)
import "recordings/fixture-verdict-then-exit-3.recording" as fixture_verdict_then_exit_3 : List(U8)
import "recordings/fixture-finding-verdict-then-exit-0.recording" as fixture_finding_verdict_then_exit_0 : List(U8)
import "recordings/fixture-two-verdicts.recording" as fixture_two_verdicts : List(U8)
import "recordings/fixture-no-verdict.recording" as fixture_no_verdict : List(U8)
import "recordings/fixture-unsent-goal-witness.recording" as fixture_unsent_goal_witness : List(U8)
import "recordings/run-passing.recording" as run_passing : List(U8)
import "recordings/run-failing.recording" as run_failing : List(U8)
import "recordings/run-interrupted.recording" as run_interrupted : List(U8)
import "recordings/run-killed.recording" as run_killed : List(U8)
import "recordings/run-members-level.recording" as run_members_level : List(U8)
import "recordings/transfers.recording" as transfers : List(U8)
import "recordings/careless-transfers.recording" as careless_transfers : List(U8)
import "recordings/generous-transfers.recording" as generous_transfers : List(U8)

saved : Str, List(U8) -> Fuzz.Example(List(U8))
saved = |name, bytes| Fuzz.saved({ name, revision: "1", bytes })

members : Model.TraceTarget(SuiteStream.State, SuiteStream.Event, SuiteStream.Row)
members = {
	..SuiteStream.config,
	examples: [
		saved("a solve member verified by its verdict", member_solve),
		saved("a profile member verified by its exit status", member_profile),
		saved("a fuzz member whose example crashes", member_finding),
		saved("a fuzz member stopped at its deadline", member_deadline),
		saved("a profile member whose worker crashed", member_crash),
		saved("a profile member whose worker the interrupt ended", member_interrupted),
		saved("a trace target's member, checked on its declared recordings", member_trace),
		saved("a frame refused for an unknown claim", fixture_unknown_claim),
		saved("a stream that ends inside a frame", fixture_truncated),
		saved("a passing verdict and exit status 3", fixture_verdict_then_exit_3),
		saved("a finding's verdict and exit status 0", fixture_finding_verdict_then_exit_0),
		saved("a second verdict", fixture_two_verdicts),
		saved("no verdict and exit status 0", fixture_no_verdict),
		saved("a goal that names a witness never sent", fixture_unsent_goal_witness),
	],
}

runs : Model.TraceTarget(SuiteRun.State, SuiteRun.Event, SuiteRun.Row)
runs = {
	..SuiteRun.config,
	examples: [saved("a suite whose members pass", run_passing), saved("a suite with failing members", run_failing), saved("an interrupted suite", run_interrupted)],
}

orders : Model.TraceTarget(TransferOrder.State, TransferOrder.Event, TransferOrder.Row)
orders = { ..TransferOrder.config, examples: [saved("the transfers target's examples", transfers)] }

target = Star.suite([Model.trace_target(members), Model.trace_target(runs), Model.trace_target(orders)])

## The goals an accepted recording reached, or the verdict that it got
## instead. A member's state has twenty fields that say little once the
## member is graded, so the member expects pin the goals and not the state.
reached : Model.TraceVerdict(state, event) -> Try(List(Str), Model.TraceVerdict(state, event))
reached = |verdict| match verdict {
	Accepted({ state: _, reached: met, unreached: _ }) => Ok(met)
	other => Err(other)
}

member : List(U8) -> Try(List(Str), Model.TraceVerdict(SuiteStream.State, SuiteStream.Event))
member = |bytes| reached(Model.check_recording(members, bytes))

# Members of real suites, as the supervisor on Windows recorded them.
expect member(member_solve) == Ok(["a member is verified by its verdict"])
expect member(member_profile) == Ok(["a member is verified by its exit status alone"])
expect member(member_finding) == Ok(["a member reports a finding"])
expect member(member_deadline) == Ok(["a worker is stopped at its deadline"])
expect member(member_crash) == Ok(["a worker is killed"])
# The interrupt reached the worker before the supervisor stopped it.
expect member(member_interrupted) == Ok(["a worker is killed"])
# A trace target is a fuzz member that runs its declared recordings and no campaign.
expect member(member_trace) == Ok(["a member is verified by its verdict"])

# The fixture worker, which breaks the protocol on request. The supervisor
# refuses each frame it must and grades each of these members an error, and
# the machine accepts every recording. The last five are the cases
# `SuiteStream.Defect` names: a supervisor with the defect passes them.
expect member(fixture_unknown_claim) == Ok(["a frame is refused"])
expect member(fixture_truncated) == Ok(["a stream ends inside a frame", "a worker's exit is recorded before its first frame"])
expect member(fixture_verdict_then_exit_3) == Ok(["a member whose verdict and exit status disagree is an error", "a worker's exit is recorded before its first frame"])
expect member(fixture_finding_verdict_then_exit_0) == Ok(["a member whose verdict and exit status disagree is an error", "a worker's exit is recorded before its first frame"])
expect member(fixture_two_verdicts) == Ok(["a frame is refused", "a worker's exit is recorded before its first frame"])
expect member(fixture_no_verdict) == Ok(["a member whose worker owes a verdict and sends none is an error"])
expect member(fixture_unsent_goal_witness) == Ok(["a frame is refused"])

# The supervisor was killed while this member ran. Its three rows are the
# start of a member, and the machine is not asked: the run did not end.
expect Model.check_recording(members, member_killed) == Incomplete({ lost: 0, ended: Bool.False })

# The `members` level holds a member's begin and end and none of its frames.
# Without what the machine needs stated, it would grade a member whose
# worker sent a verdict as one that sent none.
expect Model.check_recording(members, member_members_level) == Unreadable("the recording's detail is \"members\", and this machine needs \"frames\"")

# A file that lost a row after it was saved, or the end of one, is not a
# recording.
expect Model.check_recording(members, without_line(member_deadline, 4)) == Unreadable("the recording counts 15 rows and holds 14, so the file was cut or changed after it was saved")
expect Model.check_recording(members, member_deadline.drop_last(9)) == Unreadable("row 15: not a whole row, so the file was cut or damaged after it was saved")

# A run's rows are not a member's.
expect Model.check_recording(members, run_passing) == Unreadable("the query selects no column named accepted; it selects seq, phase, name, members, status, ending, exit_code, reason")

expect Model.check_recording(runs, run_passing) == Accepted({
	state: { place: Closed, members: 6, graded: 6, worst: 0, exit: 0 },
	reached: ["every member passes"],
	unreached: ["a member's finding or error fails the suite", "a suite is interrupted before its last member"],
})

expect Model.check_recording(runs, run_failing) == Accepted({
	state: { place: Closed, members: 6, graded: 6, worst: 2, exit: 2 },
	reached: ["a member's finding or error fails the suite"],
	unreached: ["every member passes", "a suite is interrupted before its last member"],
})

expect Model.check_recording(runs, run_interrupted) == Accepted({
	state: { place: Closed, members: 6, graded: 4, worst: 2, exit: 130 },
	reached: ["a suite is interrupted before its last member"],
	unreached: ["every member passes", "a member's finding or error fails the suite"],
})

# The `members` level holds every record this machine reads.
expect Model.check_recording(runs, run_members_level) == Accepted({
	state: { place: Closed, members: 6, graded: 6, worst: 0, exit: 0 },
	reached: ["every member passes"],
	unreached: ["a member's finding or error fails the suite", "a suite is interrupted before its last member"],
})

# The supervisor was killed, so the run has no `run.end`.
expect Model.check_recording(runs, run_killed) == Incomplete({ lost: 0, ended: Bool.False })

# Without its last row, `run.end`, the file is not the recording it says it is.
expect Model.check_recording(runs, without_line(run_interrupted, 11)) == Unreadable("the recording counts 11 rows and holds 10, so the file was cut or changed after it was saved")

# The app's own events: the careless target's example commits a transfer
# before reserving it, and the generous target's releases more than it
# reserved, which only the values show. No check in either target notices.
expect Model.check_recording(orders, transfers) == Accepted({
	state: { input: Shut, transfer: Idle, held: { transfer: 0, account: 0, amount: 0 }, closed: Bool.True, inputs: 2, transfers: 0, reserved: 0, settled: 0 },
	reached: ["a transfer is committed", "a transfer is released", "an input makes no transfer"],
	unreached: [],
})

expect Model.check_recording(orders, careless_transfers) == Violated({
	rule: "a transfer is committed or released only while it is reserved",
	at: 6,
	event: Committed({ transfer: 2, account: 3, amount: 255 }),
	before: { input: Open, transfer: Begun, held: { transfer: 0, account: 0, amount: 0 }, closed: Bool.False, inputs: 1, transfers: 2, reserved: 2, settled: 2 },
	after: { input: Open, transfer: Settled, held: { transfer: 0, account: 0, amount: 0 }, closed: Bool.False, inputs: 1, transfers: 2, reserved: 2, settled: 257 },
})

expect Model.check_recording(orders, generous_transfers) == Violated({
	rule: "a transfer commits or releases the amount it reserved, on the same account",
	at: 7,
	event: Released({ transfer: 2, account: 0, amount: 201 }),
	before: { input: Open, transfer: Held, held: { transfer: 2, account: 0, amount: 200 }, closed: Bool.False, inputs: 1, transfers: 2, reserved: 202, settled: 2 },
	after: { input: Open, transfer: Settled, held: { transfer: 2, account: 0, amount: 200 }, closed: Bool.False, inputs: 1, transfers: 2, reserved: 202, settled: 203 },
})

# The app numbers its own events, so `decode` would notice a row missing
# from the middle of an input. It cannot notice the last row missing, and
# the count can.
expect Model.check_recording(orders, without_line(transfers, 18)) == Unreadable("the recording counts 18 rows and holds 17, so the file was cut or changed after it was saved")

# A recording whose values are in another encoding is not read as JSON.
expect Model.check_recording(orders, restated(transfers, "\"payload_encoding\":\"json\"", "\"payload_encoding\":\"cbor\"")) == Unreadable("the recording's payload_encoding is \"cbor\", and this machine needs \"json\"")

## A recording without one of its lines. Line 0 states the recording, and
## line 1 is its first row.
without_line : List(U8), U64 -> List(U8)
without_line = |bytes, dropped| {
	var $kept = []
	var $index = 0
	for line in bytes.split_on('\n') {
		if !line.is_empty() {
			if $index != dropped {
				$kept = $kept.concat(line).append('\n')
			}
			$index = $index + 1
		}
	}
	$kept
}

## A recording that states one thing differently.
restated : List(U8), Str, Str -> List(U8)
restated = |bytes, from, to| match Str.from_utf8(bytes) {
	Ok(text) => Str.replace_each(text, from, to).to_utf8()
	Err(_) => bytes
}
