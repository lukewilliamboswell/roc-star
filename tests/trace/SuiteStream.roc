import star.Model

## One suite member as the supervisor records it: a worker is started, its
## frames are stored or refused, its stream ends, and the member is graded.
##
## `advance` and `refusal` hold the order of the records. The rules hold what
## the supervisor must conclude from them, and a recording is checked against
## both. `world` lists a small world of workers and a supervisor, for a
## search.
SuiteStream := [].{

	## `Solve`, `Explore` and `Fuzz` workers send a verdict. `Profile` and
	## `Bench` workers send none and are graded by their exit status. A
	## `Mutants` member runs a worker for each mutant.
	Kind : [Solve, Explore, Fuzz, Profile, Bench, Mutants]

	Role : [ForMember, ForMutant]

	Status : [Verified, PassedBounded, Improved, Inconclusive, Finding, Failed]

	## Why a member got its status, in the order the supervisor asks.
	## `VerdictExitMismatch` is a worker whose exit status contradicts its
	## verdict, and `NoVerdict` one that owes a verdict, sends none and exits
	## with status 0. Both are errors: the worker broke its protocol.
	Reason : [HostError, RecordError, Deadline, Interrupted, ModelCrash, Signaled, TruncatedFrame, NoExitStatus, VerdictExitMismatch, ByVerdict, NoVerdict, ByExitCode, ByMutants]

	Grade : { status : Status, reason : Reason }

	## What a frame says that the order of frames depends on.
	##
	## - `Witness`: an input, named by its digest.
	## - `Uses`: `needs` are witnesses the frame is refused without, and
	##   `names` are witnesses it links to.
	## - `ClaimDetail`: a row about a claim sent before it.
	## - `ProfileReport`: holds the number of inputs it reports.
	Body : [
		Witness(Str),
		ProfileWitness,
		Verdict(I64),
		Claim(I64),
		ClaimDetail(I64),
		ProfileReport(U64),
		Uses({ needs : List(Str), names : List(Str) }),
		Plain,
	]

	Exit : [Code(I64), Killed]

	Stop : [AtDeadline, OnInterrupt, OnRecordError]

	## Where the supervisor ran. The two differ once a worker is stopped at a
	## deadline or by an interrupt: on POSIX the supervisor kills the worker
	## and stores the complete frames it had already written, and on Windows
	## it stops reading and the stop record counts the bytes left in the pipe.
	System : [Windows, Posix]

	Event : [
		MemberBegin({ kind : Kind, system : System }),
		WorkerBegin(Role),
		Spawned,
		FrameBegin(Body),
		FrameEnd([Stored, Refused(Str)]),
		Invalid(Str),
		Stopped({ stop : Stop, unread : U64 }),
		Exited(Exit),
		StreamEnd({ truncated : Bool }),
		WorkerEnd([Reaped, Unreaped, Broke(Str)]),
		MemberEnd(Grade),
	]

	Place : [Outside, InMember, InWorker, InFrame(Body), Drained, Graded]

	## The member, and what its open or latest worker has done.
	State : {
		place : Place,
		system : System,
		kind : Kind,
		role : Role,
		workers : U64,
		spawned : Bool,
		stored : U64,
		sent : List(Str),
		profile_witnesses : U64,
		claims : List(I64),
		verdicts : List(I64),
		refused : Bool,
		invalid : Bool,
		stop : [Running, Stopped(Stop)],
		unread : U64,
		stored_after_stop : Bool,
		exit : [Unknown, Known(Exit)],
		exited_first : Bool,
		truncated : Bool,
		broke : Bool,
	}

	init : State
	init = {
		place: Outside,
		system: Windows,
		kind: Solve,
		role: ForMember,
		workers: 0,
		spawned: Bool.False,
		stored: 0,
		sent: [],
		profile_witnesses: 0,
		claims: [],
		verdicts: [],
		refused: Bool.False,
		invalid: Bool.False,
		stop: Running,
		unread: 0,
		stored_after_stop: Bool.False,
		exit: Unknown,
		exited_first: Bool.False,
		truncated: Bool.False,
		broke: Bool.False,
	}

	## Why `event` may not be the next record in `state`. This is the nesting
	## of the records and nothing more, so that what a supervisor concludes is
	## left to the rules, which name what they found.
	refusal : State, Event -> Try({}, Str)
	refusal = |state, event| match state.place {
		Outside => match event {
			MemberBegin(_) => Ok({})
			_ => Err("no member is open")
		}
		InMember => match event {
			WorkerBegin(ForMember) => if (state.workers == 0) Ok({}) else Err("a member that is not a mutants member has one worker")
			WorkerBegin(ForMutant) => Ok({})
			MemberEnd(_) => Ok({})
			_ => Err("no worker is open")
		}
		InWorker => match event {
			WorkerEnd(Broke(_)) => Ok({})
			_ => if state.invalid {
				Err("a stream with an invalid header is not read further")
			} else {
				match event {
					Spawned => if (state.spawned) Err("a worker is spawned once") else Ok({})
					FrameBegin(_) | Invalid(_) | StreamEnd(_) => Ok({})
					Stopped({ stop: OnRecordError, unread: _ }) => if (state.stop == Stopped(OnRecordError)) Err("a worker is stopped for a record error once") else Ok({})
					Stopped(_) => if (state.stop == Running) Ok({}) else Err("a worker is stopped once, or twice when the second stop is for a record error")
					Exited(_) => if (state.exit == Unknown) Ok({}) else Err("a worker exits once")
					_ => Err("a worker's stream is open")
				}
			}
		}
		InFrame(_) => match event {
			FrameEnd(_) => Ok({})
			_ => Err("a frame is open")
		}
		Drained => match event {
			Exited(_) => if (state.exit == Unknown) Ok({}) else Err("a worker exits once")
			WorkerEnd(Reaped) => if (state.exit == Unknown) Err("a reaped worker has an exit record") else Ok({})
			WorkerEnd(_) => Ok({})
			_ => Err("a worker's stream has ended")
		}
		Graded => Err("the member is graded")
	}

	step : State, Event -> State
	step = |state, event| match event {
		MemberBegin({ kind, system }) => { ..init, place: InMember, kind, system }
		WorkerBegin(role) => { ..init, place: InWorker, system: state.system, kind: state.kind, role, workers: state.workers + 1 }
		Spawned => { ..state, spawned: Bool.True }
		FrameBegin(body) => { ..state, place: InFrame(body) }
		FrameEnd(Refused(_)) => { ..state, place: InWorker, refused: Bool.True }
		FrameEnd(Stored) => {
			kept = { ..state, place: InWorker, stored: state.stored + 1, stored_after_stop: state.stored_after_stop or state.stop != Running }
			match state.place {
				InFrame(Witness(digest)) => if (state.sent.contains(digest)) kept else { ..kept, sent: state.sent.append(digest) }
				InFrame(ProfileWitness) => { ..kept, profile_witnesses: state.profile_witnesses + 1 }
				InFrame(Verdict(verdict)) => { ..kept, verdicts: state.verdicts.append(verdict) }
				InFrame(Claim(index)) => if (state.claims.contains(index)) kept else { ..kept, claims: state.claims.append(index) }
				_ => kept
			}
		}
		Invalid(_) => { ..state, invalid: Bool.True }
		Stopped({ stop, unread }) => { ..state, stop: Stopped(stop), unread }
		Exited(exit) => { ..state, exit: Known(exit), exited_first: state.place == InWorker and state.stored == 0 and !state.refused }
		StreamEnd({ truncated }) => { ..state, place: Drained, truncated }
		WorkerEnd(ending) => {
			..state,
			place: InMember,
			broke: match ending {
				Broke(_) => Bool.True
				_ => Bool.False
			},
		}
		MemberEnd(_) => { ..state, place: Graded }
	}

	sends_verdict : Kind -> Bool
	sends_verdict = |kind| kind == Solve or kind == Explore or kind == Fuzz

	status_of : I64 -> Status
	status_of = |verdict| match verdict {
		0 => Verified
		1 => Inconclusive
		2 => Finding
		4 => PassedBounded
		5 => Improved
		_ => Failed
	}

	## The exit status a worker gives with its verdict: 0 when it passed, 1
	## for missing evidence or a finding. Any other verdict is an error
	## whatever the exit status.
	verdict_exit : I64 -> Try(I64, [AnyExit])
	verdict_exit = |verdict| match verdict {
		0 | 4 | 5 => Ok(0)
		1 | 2 => Ok(1)
		_ => Err(AnyExit)
	}

	## What a careless supervisor trusts. The supervisor in
	## `src/suite_command.zig` has none of these: each is a mutant of the
	## small world below, and a search of it names the rule that catches it.
	##
	## - `TrustsVerdict`: a verdict stands whatever the exit status.
	## - `PassesSilence`: a worker that should send a verdict and sends none
	##   passes on exit status 0.
	## - `KeepsLastVerdict`: a second verdict replaces the first.
	## - `LinksUnsentWitness`: a frame that names a witness never sent is
	##   stored without the link.
	Defect : [TrustsVerdict, PassesSilence, KeepsLastVerdict, LinksUnsentWitness]

	## The grade of a member with one worker, from what that worker did: the
	## first reason that applies. With no defects this is the supervisor's
	## own grading.
	grade : List(Defect), State -> Grade
	grade = |defects, state| {
		failed = |reason| { status: Failed, reason }
		if state.broke {
			failed(HostError)
		} else if state.refused {
			failed(RecordError)
		} else if state.stop == Stopped(AtDeadline) {
			failed(Deadline)
		} else if state.stop == Stopped(OnInterrupt) {
			failed(Interrupted)
		} else if state.exit == Known(Killed) {
			failed(Signaled)
		} else if state.truncated {
			failed(TruncatedFrame)
		} else {
			match state.exit {
				Unknown => failed(NoExitStatus)
				Known(Killed) => failed(Signaled)
				Known(Code(code)) => match state.verdicts.last() {
					Ok(verdict) => if verdict_exit(verdict).map_ok(|expected| code != expected) == Ok(Bool.True) and !defects.contains(TrustsVerdict) {
						failed(VerdictExitMismatch)
					} else {
						{ status: status_of(verdict), reason: ByVerdict }
					}
					Err(_) => if code == 0 and sends_verdict(state.kind) and !defects.contains(PassesSilence) {
						failed(NoVerdict)
					} else {
						{
							status: match code {
								0 => Verified
								1 => Finding
								_ => Failed
							},
							reason: ByExitCode,
						}
					}
				}
			}
		}
	}

	## Whether the supervisor stores a frame or refuses it, and with what error.
	storing : List(Defect), State, Body -> [Stored, Refused(Str)]
	storing = |defects, state, body| match body {
		Uses({ needs, names }) => if !needs.all(|digest| state.sent.contains(digest)) {
			Refused("MissingExampleWitness")
		} else if !defects.contains(LinksUnsentWitness) and !names.all(|digest| state.sent.contains(digest)) {
			Refused("UnsentWitness")
		} else {
			Stored
		}
		ClaimDetail(index) => if (state.claims.contains(index)) Stored else Refused("UnknownClaimIndex")
		ProfileReport(inputs) => if (inputs == state.profile_witnesses) Stored else Refused("ProfileWitnessCount")
		Verdict(_) => if (state.verdicts.is_empty() or defects.contains(KeepsLastVerdict)) Stored else Refused("DuplicateVerdict")
		_ => Stored
	}

	## What a member's one worker did, when the member is graded on it.
	graded_worker : Model.Transition(State, Event) -> Try({ worker : State, grade : Grade }, [NotGraded])
	graded_worker = |{ before, event, after: _ }| match event {
		MemberEnd(given) => if (before.role == ForMember and before.workers == 1) Ok({ worker: before, grade: given }) else Err(NotGraded)
		_ => Err(NotGraded)
	}

	## A frame as it is stored, in a member's own worker.
	stored_frame : Model.Transition(State, Event) -> Try({ worker : State, body : Body }, [NotStored])
	stored_frame = |{ before, event, after: _ }| match (before.place, event) {
		(InFrame(body), FrameEnd(Stored)) => if (before.role == ForMember) Ok({ worker: before, body }) else Err(NotStored)
		_ => Err(NotStored)
	}

	## What must hold of any supervisor on either system.
	rules : List(Model.Rule(State, Event, Bool))
	rules = [
		Model.step_always(
			"a stored frame needs only witnesses already sent",
			|taken| match stored_frame(taken) {
				Ok({ worker, body: Uses({ needs, names: _ }) }) => needs.all(|digest| worker.sent.contains(digest))
				_ => Bool.True
			},
		),
		Model.step_always(
			"a stored frame names only witnesses already sent",
			|taken| match stored_frame(taken) {
				Ok({ worker, body: Uses({ needs: _, names }) }) => names.all(|digest| worker.sent.contains(digest))
				_ => Bool.True
			},
		),
		Model.step_always(
			"the details of a claim follow the claim",
			|taken| match stored_frame(taken) {
				Ok({ worker, body: ClaimDetail(index) }) => worker.claims.contains(index)
				_ => Bool.True
			},
		),
		Model.step_always(
			"a profile report has a witness for each input",
			|taken| match stored_frame(taken) {
				Ok({ worker, body: ProfileReport(inputs) }) => inputs == worker.profile_witnesses
				_ => Bool.True
			},
		),
		Model.step_always(
			"a worker's verdict is stored once",
			|taken| match stored_frame(taken) {
				Ok({ worker, body: Verdict(_) }) => worker.verdicts.is_empty()
				_ => Bool.True
			},
		),
		Model.step_always(
			"no frame is read after one is refused",
			|{ before, event, after: _ }| match event {
				FrameBegin(_) => !before.refused
				_ => Bool.True
			},
		),
		Model.step_always(
			"a worker is stopped for a record error when a frame was refused, and only then",
			|{ before, event, after: _ }| match event {
				Stopped({ stop: OnRecordError, unread: _ }) => before.refused
				StreamEnd(_) => !before.refused or before.stop == Stopped(OnRecordError)
				_ => Bool.True
			},
		),
		Model.step_always(
			"a member whose frame was refused is graded an error",
			|taken| match graded_worker(taken) {
				Ok({ worker, grade: given }) => !worker.refused or given.status == Failed
				Err(_) => Bool.True
			},
		),
		Model.step_always(
			"a verified member's worker exited with status 0",
			|taken| match graded_worker(taken) {
				Ok({ worker, grade: { status: Verified, reason: _ } }) => worker.exit == Known(Code(0))
				_ => Bool.True
			},
		),
		Model.step_always(
			"a member graded by its verdict exited with the status that verdict gives",
			|taken| match graded_worker(taken) {
				Ok({ worker, grade: { status: _, reason: ByVerdict } }) => match worker.verdicts.last() {
					Ok(verdict) => match verdict_exit(verdict) {
						Ok(expected) => worker.exit == Known(Code(expected))
						Err(AnyExit) => Bool.True
					}
					Err(_) => Bool.False
				}
				_ => Bool.True
			},
		),
		Model.step_always(
			"a verified member's stream ended whole and unstopped",
			|taken| match graded_worker(taken) {
				Ok({ worker, grade: { status: Verified, reason: _ } }) => !worker.truncated and !worker.invalid and !worker.refused and !worker.broke and worker.stop == Running
				_ => Bool.True
			},
		),
		Model.step_always(
			"a verified member whose worker sends verdicts sent one, and it says verified",
			|taken| match graded_worker(taken) {
				Ok({ worker, grade: { status: Verified, reason: _ } }) => !sends_verdict(worker.kind) or worker.verdicts == [0]
				_ => Bool.True
			},
		),
		Model.always("on Windows no frame is stored after the worker is stopped", |state| state.system != Windows or !state.stored_after_stop),
		Model.always("on POSIX a stopped worker leaves no telemetry unread", |state| state.system != Posix or state.unread == 0),
		Model.step_sometimes(
			"a member is verified by its verdict",
			|{ before: _, event, after: _ }| event == MemberEnd({ status: Verified, reason: ByVerdict }),
		),
		Model.step_sometimes(
			"a member is verified by its exit status alone",
			|{ before: _, event, after: _ }| event == MemberEnd({ status: Verified, reason: ByExitCode }),
		),
		Model.step_sometimes(
			"a member reports a finding",
			|{ before: _, event, after: _ }| match event {
				MemberEnd({ status: Finding, reason: _ }) => Bool.True
				_ => Bool.False
			},
		),
		Model.step_sometimes(
			"a member whose verdict and exit status disagree is an error",
			|{ before: _, event, after: _ }| event == MemberEnd({ status: Failed, reason: VerdictExitMismatch }),
		),
		Model.step_sometimes(
			"a member whose worker owes a verdict and sends none is an error",
			|{ before: _, event, after: _ }| event == MemberEnd({ status: Failed, reason: NoVerdict }),
		),
		Model.step_sometimes(
			"a frame is refused",
			|{ before: _, event, after: _ }| match event {
				FrameEnd(Refused(_)) => Bool.True
				_ => Bool.False
			},
		),
		Model.step_sometimes(
			"a stream ends inside a frame",
			|{ before, event, after: _ }| event == StreamEnd({ truncated: Bool.True }) and !before.refused,
		),
		Model.sometimes("a worker is stopped at its deadline", |state| state.stop == Stopped(AtDeadline)),
		Model.sometimes("a worker is killed", |state| state.exit == Known(Killed)),
		Model.sometimes("a worker's exit is recorded before its first frame", |state| state.exited_first and state.stored > 0),
	]

	## What only one system's supervisor can do. A search of one system's
	## world never reaches the other's, so these are goals of the searches
	## below and not of a recording.
	left_unread : Model.Rule(State, Event, Bool)
	left_unread = Model.sometimes("a stopped worker leaves telemetry unread", |state| state.unread > 0)

	stored_late : Model.Rule(State, Event, Bool)
	stored_late = Model.sometimes("a frame is stored after the worker is stopped", |state| state.stored_after_stop)

	## The supervisor's grading, checked against a recording: the grade a
	## member got is the first reason that applies to what its worker did. A
	## model run that crashed may be graded a finding from the health record
	## it left, which the recording does not hold. A worker that ends with
	## status 1 and names no failure is an error, and the recording does not
	## hold what it said either.
	follows_precedence : Model.Rule(State, Event, Bool)
	follows_precedence = Model.step_always(
		"a member's grade is the first reason that applies",
		|taken| match graded_worker(taken) {
			Ok({ worker, grade: given }) => {
				crash_finding = given == { status: Finding, reason: ModelCrash } and worker.kind == Explore and worker.exit != Known(Code(0)) and !worker.refused and worker.stop == Running and !worker.broke
				by_grade = grade([], worker)
				unnamed = given == { status: Failed, reason: ByExitCode } and by_grade == { status: Finding, reason: ByExitCode }
				crash_finding or unnamed or given == by_grade
			}
			Err(_) => Bool.True
		},
	)

	## A small world: one fuzz or profile member, a worker that sends up to
	## `frames` frames about one witness and ends in any way, and a
	## supervisor with the given defects.
	World : { system : System, defects : List(Defect), frames : U64 }

	world : World -> Model.Machine(State, Event)
	world = |{ system, defects, frames }| {
		init,
		enabled: |state| candidates(system, defects, frames, state).keep_if(|event| refusal(state, event).is_ok()),
		step,
		rules,
	}

	## The machine a recording is checked against. A recording says which
	## system made it, in its `host_os`.
	recorded : Model.Machine(State, Event)
	recorded = {
		init,
		enabled: |_| [],
		step,
		rules: rules.append(follows_precedence),
	}

	finished : State -> Bool
	finished = |state| state.place == Graded

	## The columns `queries/members.sql` selects.
	Row : {
		seq : U64,
		scope : Str,
		phase : Str,
		name : Str,
		kind : Str,
		role : Str,
		tag : Str,
		verdict : I64,
		needs : Str,
		names : Str,
		sha256 : Str,
		claim : I64,
		inputs : I64,
		accepted : I64,
		error : Str,
		reason : Str,
		status : Str,
		exited : I64,
		exit_code : I64,
		truncated : I64,
		reaped : I64,
		unread : U64,
	}

	## One member's rows as events. The app's records and the gaps in them
	## are left out, after `unbroken` has seen them.
	decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Event), Str)
	decode = |{ meta, rows }| {
		system = match meta.get("host_os") {
			Ok("windows") => Windows
			Ok(_) => Posix
			Err(_) => {
				return Err("the recording does not say which system made it")
			}
		}
		unbroken(rows.map(|row| row.seq))?
		rows.keep_if(|row| row.scope == "host" and row.name != "app.gap").map_try(|row| event_of(system, row))
	}

	## A member's records are one unbroken run of sequence numbers, because
	## the supervisor runs one member at a time. The recording says that the
	## run lost no record, which is about the database. This is about the
	## query: a record made during the member that the supervisor did not
	## mark as the member's is in the database and not among these rows, and
	## it could be the frame that breaks a rule.
	unbroken : List(U64) -> Try({}, Str)
	unbroken = |numbers| {
		var $last = 0
		for number in numbers {
			if $last != 0 and number != $last + 1 {
				return Err("record ${number.to_str()} follows record ${$last.to_str()}: a record between them is not this member's, and a member's records are one unbroken run")
			}
			$last = number
		}
		Ok({})
	}

	## What a member's recording is checked with. The machine needs:
	##
	## - this version of the table's names and payload keys;
	## - the `frames` level, because its rules are about frames: at the
	##   `members` level it would take the missing frames for frames a
	##   worker never sent;
	## - the facts of each frame, which `decode` reads from the payload;
	## - the system that made the recording, one of the three the host is
	##   built for, because the two kinds of system drain a stopped worker
	##   differently.
	config : Model.TraceTarget(State, Event, Row)
	config = {
		name: "suite-member-stream",
		machine: recorded,
		needs: [("trace_version", ["roc-star-suite-trace/1"]), ("detail", ["frames"]), ("frame_bodies", ["facts"]), ("host_os", ["windows", "linux", "macos"])],
		decode,
		allows: refusal,
		finished,
	}

	event_of : System, Row -> Try(Event, Str)
	event_of = |system, row| {
		unknown = |what, value| Err("record ${row.seq.to_str()}: unknown ${what} ${value}")
		match (row.phase, row.name) {
			("begin", "member") => match row.kind {
				"solve" => Ok(MemberBegin({ kind: Solve, system }))
				"model_explore" => Ok(MemberBegin({ kind: Explore, system }))
				"fuzz" => Ok(MemberBegin({ kind: Fuzz, system }))
				"profile" => Ok(MemberBegin({ kind: Profile, system }))
				"bench_workload" | "bench_scenario" => Ok(MemberBegin({ kind: Bench, system }))
				"model_mutants" | "fuzz_mutants" => Ok(MemberBegin({ kind: Mutants, system }))
				other => unknown("member kind", other)
			}
			("begin", "worker") => match row.role {
				"member" => Ok(WorkerBegin(ForMember))
				"mutant" => Ok(WorkerBegin(ForMutant))
				other => unknown("worker role", other)
			}
			("point", "worker.spawned") => Ok(Spawned)
			("begin", "frame") => Ok(FrameBegin(body_of(row)?))
			("end", "frame") => Ok(FrameEnd(if (row.accepted == 1) Stored else Refused(row.error)))
			("point", "stream.invalid") => Ok(Invalid(row.error))
			("point", "worker.stop") => match row.reason {
				"deadline" => Ok(Stopped({ stop: AtDeadline, unread: row.unread }))
				"interrupt" => Ok(Stopped({ stop: OnInterrupt, unread: row.unread }))
				"record_error" => Ok(Stopped({ stop: OnRecordError, unread: row.unread }))
				other => unknown("stop reason", other)
			}
			("point", "worker.exit") => Ok(Exited(if (row.exited == 1) Code(row.exit_code) else Killed))
			("point", "stream.end") => Ok(StreamEnd({ truncated: row.truncated == 1 }))
			("end", "worker") => Ok(WorkerEnd(if (!row.error.is_empty()) Broke(row.error) else if (row.reaped == 1) Reaped else Unreaped))
			("end", "member") => {
				status = match row.status {
					"verified" => Verified
					"passed_bounded" => PassedBounded
					"improved" => Improved
					"inconclusive" => Inconclusive
					"finding" => Finding
					"error" => Failed
					other => {
						return unknown("status", other)
					}
				}
				reason = match row.reason {
					"host_error" => HostError
					"record_error" => RecordError
					"deadline" => Deadline
					"interrupted" => Interrupted
					"model_crash" => ModelCrash
					"signaled" => Signaled
					"truncated_frame" => TruncatedFrame
					"no_exit_status" => NoExitStatus
					"verdict_exit_mismatch" => VerdictExitMismatch
					"verdict" => ByVerdict
					"no_verdict" => NoVerdict
					"exit_code" => ByExitCode
					"mutants" => ByMutants
					other => {
						return unknown("reason", other)
					}
				}
				Ok(MemberEnd({ status, reason }))
			}
			(phase, name) => unknown("record", "${phase} ${name}")
		}
	}

	body_of : Row -> Try(Body, Str)
	body_of = |row| match row.tag {
		"fuzz_witness" => Ok(Witness(row.sha256))
		"profile_witness" => Ok(ProfileWitness)
		"verdict" => Ok(Verdict(row.verdict))
		"solve_claims" => Ok(Claim(row.claim))
		"solve_variables" | "solve_blast_ops" | "solve_eval_nodes" => Ok(ClaimDetail(row.claim))
		"profile_report" => Ok(ProfileReport(row.inputs.to_u64_wrap()))
		_ => {
			needs = digests(row, row.needs)?
			names = digests(row, row.names)?
			if (needs.is_empty() and names.is_empty()) Ok(Plain) else Ok(Uses({ needs, names }))
		}
	}
}

## A list of digests held as JSON text in one column.
digests : SuiteStream.Row, Str -> Try(List(Str), Str)
digests = |row, text| {
	parsed : Try(List(Str), [InvalidJson(Str)])
	parsed = Json.parse(text)
	parsed.map_err(|_| "record ${row.seq.to_str()}: not a list of digests: ${text}")
}

candidates : SuiteStream.System, List(SuiteStream.Defect), U64, SuiteStream.State -> List(SuiteStream.Event)
candidates = |system, defects, frames, state| {
	reading = state.stop == Running or system == Posix
	match state.place {
		Outside => [MemberBegin({ kind: Fuzz, system }), MemberBegin({ kind: Profile, system })]
		InMember => if (state.workers == 0) [WorkerBegin(ForMember)] else [MemberEnd(SuiteStream.grade(defects, state))]
		InFrame(body) => [FrameEnd(SuiteStream.storing(defects, state, body))]
		Graded => []
		Drained => match state.exit {
			Known(_) => [WorkerEnd(Reaped)]
			Unknown => if (state.stop == Stopped(OnRecordError) or (system == Windows and state.stop != Running)) [WorkerEnd(Unreaped)] else [Exited(Killed)]
		}
		InWorker => if state.invalid {
			[WorkerEnd(Broke("InvalidTelemetryTag"))]
		} else if state.refused and state.stop != Stopped(OnRecordError) {
			[Stopped({ stop: OnRecordError, unread: 0 })]
		} else if state.refused {
			[StreamEnd({ truncated: Bool.True })]
		} else {
			sends = if reading and state.stored < frames {
				[
					FrameBegin(Witness("a")),
					FrameBegin(Verdict(0)),
					FrameBegin(Verdict(2)),
					FrameBegin(Uses({ needs: ["a"], names: [] })),
					FrameBegin(Uses({ needs: [], names: ["a"] })),
					Invalid("InvalidTelemetryTag"),
				]
			} else {
				[]
			}
			exits = if (state.stop == Running) [Exited(Code(0)), Exited(Code(1)), Exited(Code(3)), Exited(Killed)] else [Exited(Killed)]
			stops = if state.exit != Unknown {
				[]
			} else if system == Windows {
				[Stopped({ stop: AtDeadline, unread: 0 }), Stopped({ stop: AtDeadline, unread: 8 }), Stopped({ stop: OnInterrupt, unread: 0 })]
			} else {
				[Stopped({ stop: AtDeadline, unread: 0 }), Stopped({ stop: OnInterrupt, unread: 0 })]
			}
			ends = if state.exit != Unknown or (system == Windows and state.stop != Running) {
				[StreamEnd({ truncated: Bool.False }), StreamEnd({ truncated: Bool.True })]
			} else {
				[]
			}
			sends.concat(exits).concat(stops).concat(ends)
		}
	}
}

careful : SuiteStream.World
careful = { system: Windows, defects: [], frames: 2 }

with_goal : SuiteStream.World, Model.Rule(SuiteStream.State, SuiteStream.Event, Bool) -> Model.Machine(SuiteStream.State, SuiteStream.Event)
with_goal = |small, goal| {
	machine = SuiteStream.world(small)
	{ ..machine, rules: machine.rules.append(goal) }
}

# Every run of the small world on each system, with a supervisor that has
# none of the defects. Each system reaches its own goal and never the other's.
expect Model.check(with_goal(careful, SuiteStream.left_unread), { depth: 20 }) == { verdict: Holds(Exhausted), states: 2075, depth: 11 }
expect Model.check(with_goal({ ..careful, system: Posix }, SuiteStream.stored_late), { depth: 20 }) == { verdict: Holds(Exhausted), states: 2711, depth: 12 }
expect Model.check(with_goal(careful, SuiteStream.stored_late), { depth: 20 }).verdict == Unreached({ rule: "a frame is stored after the worker is stopped", extent: Exhausted })
expect Model.check(with_goal({ ..careful, system: Posix }, SuiteStream.left_unread), { depth: 20 }).verdict == Unreached({ rule: "a stopped worker leaves telemetry unread", extent: Exhausted })

# Each defect as a mutant of the supervisor, by a shortest run that shows it.
expect Model.check(SuiteStream.world({ ..careful, defects: [PassesSilence] }), { depth: 20 }).verdict == Violated({
	rule: "a verified member whose worker sends verdicts sent one, and it says verified",
	trace: [MemberBegin({ kind: Fuzz, system: Windows }), WorkerBegin(ForMember), Exited(Code(0)), StreamEnd({ truncated: Bool.False }), WorkerEnd(Reaped), MemberEnd({ status: Verified, reason: ByExitCode })],
})

expect Model.check(SuiteStream.world({ ..careful, defects: [TrustsVerdict] }), { depth: 20 }).verdict == Violated({
	rule: "a verified member's worker exited with status 0",
	trace: [MemberBegin({ kind: Fuzz, system: Windows }), WorkerBegin(ForMember), FrameBegin(Verdict(0)), FrameEnd(Stored), Exited(Code(1)), StreamEnd({ truncated: Bool.False }), WorkerEnd(Reaped), MemberEnd({ status: Verified, reason: ByVerdict })],
})

expect Model.check(SuiteStream.world({ ..careful, defects: [KeepsLastVerdict] }), { depth: 20 }).verdict == Violated({
	rule: "a worker's verdict is stored once",
	trace: [MemberBegin({ kind: Fuzz, system: Windows }), WorkerBegin(ForMember), FrameBegin(Verdict(0)), FrameEnd(Stored), FrameBegin(Verdict(0)), FrameEnd(Stored)],
})

expect Model.check(SuiteStream.world({ ..careful, defects: [LinksUnsentWitness] }), { depth: 20 }).verdict == Violated({
	rule: "a stored frame names only witnesses already sent",
	trace: [MemberBegin({ kind: Fuzz, system: Windows }), WorkerBegin(ForMember), FrameBegin(Uses({ needs: [], names: ["a"] })), FrameEnd(Stored)],
})

# What the nesting alone refuses, with its reason.
expect SuiteStream.refusal(SuiteStream.init, WorkerBegin(ForMember)) == Err("no member is open")
expect SuiteStream.refusal(SuiteStream.step(SuiteStream.init, MemberBegin({ kind: Solve, system: Posix })), FrameBegin(Plain)) == Err("no worker is open")

expect SuiteStream.unbroken([41, 42, 43]) == Ok({})
expect SuiteStream.unbroken([41, 42, 44]) == Err("record 44 follows record 42: a record between them is not this member's, and a member's records are one unbroken run")
