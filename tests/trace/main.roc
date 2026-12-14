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
# Each file under `recordings/` holds the rows `validate` gave a target for
# one recording. The `member-`, `run-` and transfer files come from suites of
# real targets. The `fixture-` files come from the same supervisor running
# `tests/native/suite_worker_fixture.zig`, a worker that misbehaves on
# request.

import star.Fuzz
import star.Model
import star.Star
import SuiteStream
import SuiteRun
import TransferOrder
import "recordings/member-solve.jsonl" as member_solve : List(U8)
import "recordings/member-profile.jsonl" as member_profile : List(U8)
import "recordings/member-finding.jsonl" as member_finding : List(U8)
import "recordings/member-deadline.jsonl" as member_deadline : List(U8)
import "recordings/member-crash.jsonl" as member_crash : List(U8)
import "recordings/member-interrupted.jsonl" as member_interrupted : List(U8)
import "recordings/member-trace.jsonl" as member_trace : List(U8)
import "recordings/fixture-unknown-claim.jsonl" as fixture_unknown_claim : List(U8)
import "recordings/fixture-truncated.jsonl" as fixture_truncated : List(U8)
import "recordings/fixture-verdict-then-exit-3.jsonl" as fixture_verdict_then_exit_3 : List(U8)
import "recordings/fixture-finding-verdict-then-exit-0.jsonl" as fixture_finding_verdict_then_exit_0 : List(U8)
import "recordings/fixture-two-verdicts.jsonl" as fixture_two_verdicts : List(U8)
import "recordings/fixture-no-verdict.jsonl" as fixture_no_verdict : List(U8)
import "recordings/fixture-unsent-goal-witness.jsonl" as fixture_unsent_goal_witness : List(U8)
import "recordings/run-passing.jsonl" as run_passing : List(U8)
import "recordings/run-failing.jsonl" as run_failing : List(U8)
import "recordings/run-interrupted.jsonl" as run_interrupted : List(U8)
import "recordings/transfers.jsonl" as transfers : List(U8)
import "recordings/careless-transfers.jsonl" as careless_transfers : List(U8)
import "recordings/generous-transfers.jsonl" as generous_transfers : List(U8)

saved : Str, List(U8) -> Fuzz.Example(List(U8))
saved = |name, bytes| Fuzz.saved({ name, revision: "1", bytes })

target = Star.suite([
	Model.trace_target({
		name: "suite-member-stream",
		machine: SuiteStream.recorded,
		decode: SuiteStream.decode,
		allows: SuiteStream.refusal,
		finished: SuiteStream.finished,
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
	}),
	Model.trace_target({
		name: "suite-run",
		machine: SuiteRun.machine,
		decode: SuiteRun.decode,
		allows: SuiteRun.refusal,
		finished: SuiteRun.finished,
		examples: [saved("a suite whose members pass", run_passing), saved("a suite with failing members", run_failing), saved("an interrupted suite", run_interrupted)],
	}),
	Model.trace_target({
		name: "transfer-order",
		machine: TransferOrder.machine,
		decode: TransferOrder.decode,
		allows: TransferOrder.refusal,
		finished: TransferOrder.finished,
		examples: [saved("the transfers target's examples", transfers)],
	}),
])

## What a recording came to: the goals an accepted one reached, or the rule
## or reason that rejected it.
Outcome : [Accepted(List(Str)), Broke(Str), Refused(Str), Unfinished, Unreadable(Str)]

outcome : Try(Model.TraceVerdict(state, event), Str) -> Outcome
outcome = |checked| match checked {
	Err(problem) => Unreadable(problem)
	Ok(Accepted({ state: _, reached, unreached: _ })) => Accepted(reached)
	Ok(Violated({ rule, at: _, event: _, before: _, after: _ })) => Broke(rule)
	Ok(ViolatedAtStart({ rule, state: _ })) => Broke(rule)
	Ok(Refused({ at: _, event: _, state: _, why })) => Refused(why)
	Ok(Unfinished(_)) => Unfinished
}

member : List(U8) -> Outcome
member = |bytes| outcome(SuiteStream.decode(bytes).map_ok(|events| Model.check_trace(SuiteStream.recorded, { allows: SuiteStream.refusal, finished: SuiteStream.finished }, events)))

run : List(U8) -> Outcome
run = |bytes| outcome(SuiteRun.decode(bytes).map_ok(|events| Model.check_trace(SuiteRun.machine, { allows: SuiteRun.refusal, finished: SuiteRun.finished }, events)))

app_events : List(U8) -> Outcome
app_events = |bytes| outcome(TransferOrder.decode(bytes).map_ok(|events| Model.check_trace(TransferOrder.machine, { allows: TransferOrder.refusal, finished: TransferOrder.finished }, events)))

# Members of real suites, as the supervisor on Windows recorded them.
expect member(member_solve) == Accepted(["a member is verified by its verdict"])
expect member(member_profile) == Accepted(["a member is verified by its exit status alone"])
expect member(member_finding) == Accepted(["a member reports a finding"])
expect member(member_deadline) == Accepted(["a worker is stopped at its deadline"])
expect member(member_crash) == Accepted(["a worker is killed"])
# The interrupt reached the worker before the supervisor stopped it.
expect member(member_interrupted) == Accepted(["a worker is killed"])
# A trace target is a fuzz member that runs its declared recordings and no campaign.
expect member(member_trace) == Accepted(["a member is verified by its verdict"])

# The fixture worker, which breaks the protocol on request. The supervisor
# refuses each frame it must and grades each of these members an error, and
# the machine accepts every recording. The last five are the cases
# `SuiteStream.Defect` names: a supervisor with the defect passes them.
expect member(fixture_unknown_claim) == Accepted(["a frame is refused"])
expect member(fixture_truncated) == Accepted(["a stream ends inside a frame", "a worker's exit is recorded before its first frame"])
expect member(fixture_verdict_then_exit_3) == Accepted(["a member whose verdict and exit status disagree is an error", "a worker's exit is recorded before its first frame"])
expect member(fixture_finding_verdict_then_exit_0) == Accepted(["a member whose verdict and exit status disagree is an error", "a worker's exit is recorded before its first frame"])
expect member(fixture_two_verdicts) == Accepted(["a frame is refused", "a worker's exit is recorded before its first frame"])
expect member(fixture_no_verdict) == Accepted(["a member whose worker owes a verdict and sends none is an error"])
expect member(fixture_unsent_goal_witness) == Accepted(["a frame is refused"])

# A recording cut after its fourth row is not a member's whole run, and one
# that lost a row is not a recording.
expect member(lines(member_deadline, |index| index < 4)) == Unfinished
expect member(lines(member_deadline, |index| index != 3)) == Unreadable("sequence number 6 follows 4 where 5 was due")

expect run(run_passing) == Accepted(["every member passes"])
expect run(run_failing) == Accepted(["a member's finding or error fails the suite"])
expect run(run_interrupted) == Accepted(["a suite is interrupted before its last member"])
# Without its last row, `run.end`, the run did not end.
expect run(lines(run_interrupted, |index| index < 10)) == Unfinished

# The app's own events: the careless target's example commits a transfer
# before reserving it, and the generous target's releases more than it
# reserved, which only the values show. No check in either target notices.
expect app_events(transfers) == Accepted(["a transfer is committed", "a transfer is released", "an input makes no transfer"])
expect app_events(careless_transfers) == Broke("a transfer is committed or released only while it is reserved")
expect app_events(generous_transfers) == Broke("a transfer commits or releases the amount it reserved, on the same account")
# The rows before a member's first app event are no recording of the app.
expect app_events(lines(transfers, |index| index < 3)) == Unreadable("the member recorded no app event")

## The lines of a recording that `keep` chooses by index.
lines : List(U8), (U64 -> Bool) -> List(U8)
lines = |bytes, keep| {
	var $kept = []
	var $index = 0
	for line in bytes.split_on('\n') {
		if !line.is_empty() {
			if keep($index) {
				$kept = $kept.concat(line).append('\n')
			}
			$index = $index + 1
		}
	}
	$kept
}
