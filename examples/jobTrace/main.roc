app [target] { star: platform "../../platform/main.roc" }

# A recorded run of a job runner, checked against a model of a job's life.
#
#     roc test main.roc
#     roc build --fuzz main.roc --output=jobs
#     ./jobs replay recordings/accepted.jsonl
#     ./jobs show recordings/violated.jsonl
#
# `queries/jobs.sql` selects a recording's rows, and each file under
# `recordings/` holds the rows of one run as JSON lines.

import star.Fuzz
import star.Model
import "recordings/accepted.jsonl" as accepted : List(U8)
import "recordings/violated.jsonl" as violated : List(U8)
import "recordings/refused.jsonl" as refused : List(U8)
import "recordings/truncated.jsonl" as truncated : List(U8)
import "recordings/cut.jsonl" as cut : List(U8)
import "recordings/lost-record.jsonl" as lost_record : List(U8)

## What the host records of a job: it is requested, a worker starts it, it
## completes with an answer or a failure, and the result is delivered to the
## app. `Ended` is the record that closes a run.
Event : [Requested(U64), Started(U64), Completed(U64, Outcome), Delivered(U64), Ended]

Outcome : [Answered, Failed]

Phase : [Asked, Running, Done(Outcome)]

## The jobs not yet delivered, oldest first, the highest id seen, and whether
## the run has ended.
State : { open : List({ id : U64, phase : Phase }), newest : U64, ended : Bool }

phase_of : State, U64 -> Try(Phase, [Unknown])
phase_of = |state, id| match state.open.find_first(|job| job.id == id) {
	Ok(job) => Ok(job.phase)
	Err(_) => Err(Unknown)
}

moved : State, U64, Phase -> State
moved = |state, id, phase| { ..state, open: state.open.map(|job| if (job.id == id) { id, phase } else job) }

running : State -> U64
running = |state| state.open.count_if(|job| job.phase == Running)

completed : State, U64 -> Bool
completed = |state, id| match phase_of(state, id) {
	Ok(Done(_)) => Bool.True
	_ => Bool.False
}

## Where a job stands, for the reason an event is refused.
standing : State, U64 -> Str
standing = |state, id| match phase_of(state, id) {
	Ok(Asked) => "job ${id.to_str()} has not started"
	Ok(Running) => "job ${id.to_str()} is running"
	Ok(Done(_)) => "job ${id.to_str()} has completed"
	Err(Unknown) => "job ${id.to_str()} is not open"
}

## The state after `event`, or the reason the event may not happen in this
## state. `step`, `enabled` and `allows` all ask this one function.
advance : State, Event -> Try(State, Str)
advance = |state, event| {
	if state.ended {
		return Err("the run has ended")
	}
	match event {
		Requested(id) => if (id > state.newest) Ok({ ..state, newest: id, open: state.open.append({ id, phase: Asked }) }) else Err("a new job has a higher id than the last: job ${id.to_str()} follows job ${state.newest.to_str()}")
		Started(id) => if (phase_of(state, id) == Ok(Asked)) Ok(moved(state, id, Running)) else Err("a job starts once, after it is requested: ${standing(state, id)}")
		Completed(id, outcome) => if (phase_of(state, id) == Ok(Running)) Ok(moved(state, id, Done(outcome))) else Err("a job completes while it runs: ${standing(state, id)}")
		Delivered(id) => if (completed(state, id)) Ok({ ..state, open: state.open.drop_if(|job| job.id == id) }) else Err("a job is delivered after it completes: ${standing(state, id)}")
		Ended => if (state.open.is_empty()) Ok({ ..state, ended: Bool.True }) else Err("the run ends after every job is delivered: ${state.open.len().to_str()} still open")
	}
}

expect advance(machine.init, Requested(1)).is_ok()
expect advance(machine.init, Started(1)) == Err("a job starts once, after it is requested: job 1 is not open")

## A world small enough to search: two jobs.
small_world : State -> List(Event)
small_world = |state| {
	var $events = [Ended]
	if state.newest < 2 {
		$events = $events.append(Requested(state.newest + 1))
	}
	for job in state.open {
		$events = $events.concat([Started(job.id), Completed(job.id, Answered), Completed(job.id, Failed), Delivered(job.id)])
	}
	$events.keep_if(|event| advance(state, event).is_ok())
}

## The first rule restates what `advance` allows, so the search checks
## `advance` against it, and a recording that breaks it is `Refused`, with
## the reason `advance` gives, before the rule is asked. The second is about
## something `advance` does not decide and a world of two jobs cannot break:
## only a recording can show three jobs running, and it is then `Violated`
## by name.
machine : Model.Machine(State, Event)
machine = {
	init: { open: [], newest: 0, ended: Bool.False },
	enabled: small_world,
	step: |state, event| advance(state, event) ?? state,
	rules: [
		Model.step_always(
			"a job is delivered once, after it completes",
			|{ before, event, after: _ }| match event {
				Delivered(id) => completed(before, id)
				_ => Bool.True
			},
		),
		Model.always("at most two jobs run at once", |state| running(state) <= 2),
		Model.sometimes("a job fails", |state| state.open.any(|job| job.phase == Done(Failed))),
		Model.sometimes("two jobs run at once", |state| running(state) == 2),
		Model.step_sometimes("the run ends with every job delivered", |{ before: _, event, after }| event == Ended and after.ended),
	],
}

## Every run of the small world.
expect Model.check(machine, { depth: 20 }) == { verdict: Holds(Exhausted), states: 34, depth: 9 }

## The columns `queries/jobs.sql` selects. `id` is NULL on the end record
## and `outcome` on every record but `job.completed`. `lost` counts the
## records missing from the whole recording.
Row : { seq : U64, name : Str, id : Try(U64, [Null]), outcome : Try(Str, [Null]), lost : U64 }

## A recording's rows as events. The query has left out the records that are
## not the host's job records, so the sequence numbers have gaps and `lost`
## says whether the recording is whole.
decode : List(U8) -> Try(List(Event), Str)
decode = |bytes| {
	rows : List(Row)
	rows = Model.json_lines(bytes)?
	Model.none_lost(rows, |row| row.lost)?
	rows.map_try(
		|row| match (row.name, row.id, row.outcome) {
			("job.requested", Ok(id), _) => Ok(Requested(id))
			("job.started", Ok(id), _) => Ok(Started(id))
			("job.completed", Ok(id), Ok("ok")) => Ok(Completed(id, Answered))
			("job.completed", Ok(id), Ok("error")) => Ok(Completed(id, Failed))
			("job.delivered", Ok(id), _) => Ok(Delivered(id))
			("run.end", _, _) => Ok(Ended)
			_ => Err("row ${row.seq.to_str()}: not a job record this build knows: ${Str.inspect(row)}")
		},
	)
}

## `allows` is `advance` without the state: the reason a refusal gives is
## the one `advance` gave. `finished` requires the end record.
checks = {
	allows: |state, event| advance(state, event).map_ok(|_| {}),
	finished: |state| state.ended,
}

## A short run pinned as events.
expect Model.check_trace(machine, checks, [Requested(1), Started(1), Completed(1, Answered), Delivered(1), Ended]).is_accepted()

## The recordings beside this file, pinned as they are.
verdict : List(U8) -> Try(Model.TraceVerdict(State, Event), Str)
verdict = |bytes| Ok(Model.check_trace(machine, checks, decode(bytes)?))

expect verdict(accepted) == Ok(Accepted({ state: { open: [], newest: 2, ended: Bool.True }, reached: Model.goals(machine), unreached: [] }))

expect verdict(violated) == Ok(
	Violated({
		rule: "at most two jobs run at once",
		at: 5,
		event: Started(3),
		before: { open: [{ id: 1, phase: Running }, { id: 2, phase: Running }, { id: 3, phase: Asked }], newest: 3, ended: Bool.False },
		after: { open: [{ id: 1, phase: Running }, { id: 2, phase: Running }, { id: 3, phase: Running }], newest: 3, ended: Bool.False },
	}),
)

expect verdict(refused) == Ok(Refused({ at: 2, event: Delivered(1), state: { open: [{ id: 1, phase: Running }], newest: 1, ended: Bool.False }, why: "a job is delivered after it completes: job 1 is running" }))

expect verdict(truncated) == Ok(Unfinished({ state: { open: [{ id: 2, phase: Done(Failed) }], newest: 2, ended: Bool.False } }))

## A file cut inside a line is not a recording. Nor is one that lost a
## record, even a record the query does not select: every job record is
## there, and the run would otherwise be accepted.
expect verdict(cut) == Err("line 7: unterminated string: {\"seq\":10,\"name\":\"job.comp")

expect verdict(lost_record) == Err("the recording lost 1 record")

## Rows the decoder does not know are errors, and never skipped.
expect decode("{\"seq\":1,\"name\":\"job.completed\",\"id\":1,\"outcome\":\"late\",\"lost\":0}".to_utf8()) == Err("row 1: not a job record this build knows: { id: Ok(1), lost: 0, name: \"job.completed\", outcome: Ok(\"late\"), seq: 1 }")

## `TARGET check` runs the accepted recording, and grades the goals over it.
target = Model.trace_target({
	name: "job lifecycle",
	machine,
	decode,
	allows: checks.allows,
	finished: checks.finished,
	examples: [Fuzz.saved({ name: "a run of two jobs", revision: "1", bytes: accepted })],
})
