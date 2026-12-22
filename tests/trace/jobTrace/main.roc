app [target] { star: platform "../../../platform/main.roc" }

# A recorded run of a job runner, checked against a model of a job's life.
#
#     roc test main.roc
#     roc build --fuzz main.roc --output=jobs
#     ./jobs validate capture.sqlite --query-file=queries/jobs.sql
#     ./jobs replay recordings/accepted.recording
#     ./jobs show recordings/violated.recording
#
# `queries/jobs.sql` selects a recording's rows, and each file under
# `recordings/` is one run as `validate` saved it. `show` prints one.

import star.Fuzz
import star.Model
import "recordings/accepted.recording" as accepted : List(U8)
import "recordings/violated.recording" as violated : List(U8)
import "recordings/refused.recording" as refused : List(U8)
import "recordings/truncated.recording" as truncated : List(U8)
import "recordings/lost-record.recording" as lost_record : List(U8)
import "recordings/errors-level.recording" as errors_level : List(U8)
import "recordings/cut.recording" as cut : List(U8)
import "recordings/row-removed.recording" as row_removed : List(U8)
import "recordings/no-header.recording" as no_header : List(U8)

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
## and `outcome` on every record but `job.completed`.
Row : { seq : U64, name : Str, id : Try(U64, [Null]), outcome : Try(Str, [Null]) }

## A recording's rows as events. A row this build does not know is an
## error, and never skipped.
decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Event), Str)
decode = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| match (row.name, row.id, row.outcome) {
		("job.requested", Ok(id), _) => Ok(Requested(id))
		("job.started", Ok(id), _) => Ok(Started(id))
		("job.completed", Ok(id), Ok("ok")) => Ok(Completed(id, Answered))
		("job.completed", Ok(id), Ok("error")) => Ok(Completed(id, Failed))
		("job.delivered", Ok(id), _) => Ok(Delivered(id))
		("run.end", _, _) => Ok(Ended)
		_ => Err("not a job record this build knows: ${Str.inspect(row)}")
	},
)

expect decode({ meta: Dict.empty(), rows: [{ seq: 3, name: "job.requested", id: Ok(1), outcome: Err(Null) }] }) == Ok([Requested(1)])
expect decode({ meta: Dict.empty(), rows: [{ seq: 8, name: "job.completed", id: Ok(1), outcome: Ok("late") }] }) == Err("row 1: not a job record this build knows: { id: Ok(1), name: \"job.completed\", outcome: Ok(\"late\"), seq: 8 }")

## What a recording is checked with. The host records a job's life at its
## `default` and `debug` levels and not at `errors`, so the machine needs
## one of the first two: a recording made at `errors` holds no job at all,
## and would otherwise be a run that breaks no rule. `allows` is `advance`
## without the state, so the reason a refusal gives is the one `advance`
## gave. `finished` requires the end record.
config : Model.TraceTarget(State, Event, Row)
config = {
	name: "job lifecycle",
	machine,
	needs: [("detail", ["default", "debug"])],
	decode,
	allows: |state, event| advance(state, event).map_ok(|_| {}),
	finished: |state| state.ended,
	examples: [Fuzz.saved({ name: "a run of two jobs", revision: "1", bytes: accepted })],
}

## A short run pinned as events.
expect Model.check_trace(machine, { allows: config.allows, finished: config.finished }, [Requested(1), Started(1), Completed(1, Answered), Delivered(1), Ended]).is_accepted()

## The recordings beside this file, pinned as they are.
expect Model.check_recording(config, accepted) == Accepted({ state: { open: [], newest: 2, ended: Bool.True }, reached: Model.goals(machine), unreached: [] })

expect Model.check_recording(config, violated) == Violated({
	rule: "at most two jobs run at once",
	at: 5,
	event: Started(3),
	before: { open: [{ id: 1, phase: Running }, { id: 2, phase: Running }, { id: 3, phase: Asked }], newest: 3, ended: Bool.False },
	after: { open: [{ id: 1, phase: Running }, { id: 2, phase: Running }, { id: 3, phase: Running }], newest: 3, ended: Bool.False },
})

expect Model.check_recording(config, refused) == Refused({ at: 2, event: Delivered(1), state: { open: [{ id: 1, phase: Running }], newest: 1, ended: Bool.False }, why: "a job is delivered after it completes: job 1 is running" })

## A run that crashed before its last records has no end, and a run whose
## recorder dropped a record is not whole. The second lost a record the
## query does not select: its rows are those of `accepted`, and the machine
## is not asked.
expect Model.check_recording(config, truncated) == Incomplete({ lost: 0, ended: Bool.False })

expect Model.check_recording(config, lost_record) == Incomplete({ lost: 1, ended: Bool.True })

## A run recorded at the `errors` level holds the end record and no job.
## Without `needs` the machine would accept it.
expect Model.check_recording(config, errors_level) == Unreadable("the recording's detail is \"errors\", and this machine needs \"default\" or \"debug\"")

expect Model.check_recording({ ..config, needs: [] }, errors_level).is_accepted()

## A file cut inside a row is not a recording, and nor are rows saved
## without what `validate` states ahead of them.
expect Model.check_recording(config, cut) == Unreadable("row 9: not a whole row, so the file was cut or damaged after it was saved")

## Nor is a file that lost a whole row after it was saved. This one is
## `accepted` without the line that starts job 2. The machine would refuse
## those rows as a run that completes a job it never started, which the app
## did not do.
expect Model.check_recording(config, row_removed) == Unreadable("the recording counts 9 rows and holds 8, so the file was cut or changed after it was saved")

expect !Model.check_recording(config, no_header).is_accepted()

## `TARGET check` runs the accepted recording, and grades the goals over it.
target = Model.trace_target(config)
