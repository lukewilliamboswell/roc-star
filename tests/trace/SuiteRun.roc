import star.Model

## A whole suite run as the supervisor records it: the suite begins, each
## member is graded in turn, the suite ends with an exit status, and the
## run's last record repeats it and gives the reason for it.
SuiteRun := [].{

	Status : [Verified, PassedBounded, Improved, Inconclusive, Finding, Failed]

	## The word `run.end` gives for what brought the end about.
	Reason : [Completed, Findings, Failed, Interrupt, HostError]

	## `Interrupted` is exit status 130, which the suite takes when it is
	## interrupted whatever its members got.
	Event : [
		SuiteBegin(U64),
		MemberGraded(Status),
		SuiteEnd(U64),
		RunEnd({ ending : [Exit, Interrupted, Error], exit : U64, reason : Reason }),
	]

	## `worst` is the highest exit status any graded member asks for.
	State : { place : [Before, Running, Ended, Closed], members : U64, graded : U64, worst : U64, exit : U64 }

	init : State
	init = { place: Before, members: 0, graded: 0, worst: 0, exit: 0 }

	exit_of : Status -> U64
	exit_of = |status| match status {
		Verified | PassedBounded | Improved => 0
		Inconclusive | Finding => 1
		Failed => 2
	}

	## The reason a suite gives with its exit status.
	reason_of : U64 -> Reason
	reason_of = |exit| match exit {
		0 => Completed
		130 => Interrupt
		2 => Failed
		_ => Findings
	}

	refusal : State, Event -> Try({}, Str)
	refusal = |state, event| match (state.place, event) {
		(Before, SuiteBegin(_)) => Ok({})
		(Before, _) => Err("the suite has not begun")
		(Running, MemberGraded(_)) => if (state.graded < state.members) Ok({}) else Err("every member the suite declared is graded")
		(Running, SuiteEnd(_)) => Ok({})
		# A supervisor that fails says so in the run's last record and ends no suite.
		(Running, RunEnd({ ending: Error, exit: _, reason: _ })) => Ok({})
		(Running, _) => Err("the suite is running")
		(Ended, RunEnd(_)) => Ok({})
		(Ended, _) => Err("the suite has ended")
		(Closed, _) => Err("the run has ended")
	}

	step : State, Event -> State
	step = |state, event| match event {
		SuiteBegin(members) => { ..state, place: Running, members }
		MemberGraded(status) => { ..state, graded: state.graded + 1, worst: state.worst.max(exit_of(status)) }
		SuiteEnd(exit) => { ..state, place: Ended, exit }
		RunEnd(_) => { ..state, place: Closed }
	}

	finished : State -> Bool
	finished = |state| state.place == Closed

	rules : List(Model.Rule(State, Event, Bool))
	rules = [
		Model.step_always(
			"a suite exits with its worst member's status, or with 130 when interrupted",
			|{ before, event, after: _ }| match event {
				SuiteEnd(exit) => exit == 130 or exit == before.worst
				_ => Bool.True
			},
		),
		Model.step_always(
			"a suite that was not interrupted graded every member",
			|{ before, event, after: _ }| match event {
				SuiteEnd(exit) => exit == 130 or before.graded == before.members
				_ => Bool.True
			},
		),
		Model.step_always(
			"the run's last record repeats the suite's exit status",
			|{ before, event, after: _ }| match event {
				RunEnd({ ending: Exit, exit, reason: _ }) => before.place == Ended and exit == before.exit and exit != 130
				RunEnd({ ending: Interrupted, exit, reason: _ }) => before.place == Ended and exit == before.exit and exit == 130
				_ => Bool.True
			},
		),
		Model.step_always(
			"the run's last record gives the reason for its exit status",
			|{ before: _, event, after: _ }| match event {
				RunEnd({ ending: Error, exit, reason }) => exit == 2 and reason == HostError
				RunEnd({ ending: _, exit, reason }) => reason == reason_of(exit)
				_ => Bool.True
			},
		),
		Model.step_always(
			"the supervisor does not fail",
			|{ before: _, event, after: _ }| match event {
				RunEnd({ ending: Error, exit: _, reason: _ }) => Bool.False
				_ => Bool.True
			},
		),
		Model.step_sometimes("every member passes", |{ before, event, after: _ }| event == SuiteEnd(0) and before.graded == before.members and before.members > 0),
		Model.step_sometimes("a member's finding or error fails the suite", |{ before: _, event, after: _ }| event == SuiteEnd(1) or event == SuiteEnd(2)),
		Model.step_sometimes("a suite is interrupted before its last member", |{ before, event, after: _ }| event == SuiteEnd(130) and before.graded < before.members),
	]

	## A small world: two members, any grades, an interrupt at any moment.
	machine : Model.Machine(State, Event)
	machine = {
		init,
		enabled: |state| match state.place {
			Before => [SuiteBegin(2)]
			Running => {
				grades = if (state.graded < state.members) [MemberGraded(Verified), MemberGraded(Finding), MemberGraded(Failed)] else [SuiteEnd(state.worst)]
				grades.append(SuiteEnd(130))
			}
			Ended => [RunEnd({ ending: if (state.exit == 130) Interrupted else Exit, exit: state.exit, reason: reason_of(state.exit) })]
			Closed => []
		},
		step,
		rules,
	}

	## The columns `queries/run.sql` selects.
	Row : { seq : U64, phase : Str, name : Str, members : U64, status : Str, ending : Str, exit_code : U64, reason : Str }

	## The suite's rows as events. A member's begin record says nothing the
	## machine reads.
	decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Event), Str)
	decode = |{ meta: _, rows }| {
		rows.keep_if(|row| row.phase != "begin" or row.name == "suite").map_try(
			|row| match (row.phase, row.name) {
				("begin", "suite") => Ok(SuiteBegin(row.members))
				("end", "suite") => Ok(SuiteEnd(row.exit_code))
				("end", "member") => match row.status {
					"verified" => Ok(MemberGraded(Verified))
					"passed_bounded" => Ok(MemberGraded(PassedBounded))
					"improved" => Ok(MemberGraded(Improved))
					"inconclusive" => Ok(MemberGraded(Inconclusive))
					"finding" => Ok(MemberGraded(Finding))
					"error" => Ok(MemberGraded(Failed))
					other => Err("record ${row.seq.to_str()}: unknown status ${other}")
				}
				("point", "run.end") => {
					reason = match row.reason {
						"completed" => Completed
						"findings" => Findings
						"error" => Failed
						"interrupted" => Interrupt
						"host_error" => HostError
						other => {
							return Err("record ${row.seq.to_str()}: unknown reason ${other}")
						}
					}
					match row.ending {
						"exit" => Ok(RunEnd({ ending: Exit, exit: row.exit_code, reason }))
						"interrupted" => Ok(RunEnd({ ending: Interrupted, exit: row.exit_code, reason }))
						"error" => Ok(RunEnd({ ending: Error, exit: row.exit_code, reason }))
						other => Err("record ${row.seq.to_str()}: unknown ending ${other}")
					}
				}
				(phase, name) => Err("record ${row.seq.to_str()}: unknown record ${phase} ${name}")
			},
		)
	}

	## What a run's recording is checked with. The machine needs this
	## version of the table's names and payload keys, and the suite's and
	## the members' records, which the `members` and `frames` levels both
	## hold.
	config : Model.TraceTarget(State, Event, Row)
	config = {
		name: "suite-run",
		machine,
		needs: [("trace_version", ["roc-star-suite-trace/1"]), ("detail", ["members", "frames"])],
		decode,
		allows: refusal,
		finished,
	}
}

expect Model.check(SuiteRun.machine, { depth: 10 }) == { verdict: Holds(Exhausted), states: 28, depth: 5 }

# A supervisor that reports success after a member failed.
expect Model.check_trace(
	SuiteRun.machine,
	{ allows: SuiteRun.refusal, finished: SuiteRun.finished },
	[SuiteBegin(1), MemberGraded(Failed), SuiteEnd(0), RunEnd({ ending: Exit, exit: 0, reason: Completed })],
) == Violated({
	rule: "a suite exits with its worst member's status, or with 130 when interrupted",
	at: 2,
	event: SuiteEnd(0),
	before: { place: Running, members: 1, graded: 1, worst: 2, exit: 0 },
	after: { place: Ended, members: 1, graded: 1, worst: 2, exit: 0 },
})

# A run whose events stop before `run.end` is not finished. A saved file
# cannot show this: one cut there no longer holds the rows it counts.
expect Model.check_trace(
	SuiteRun.machine,
	{ allows: SuiteRun.refusal, finished: SuiteRun.finished },
	[SuiteBegin(1), MemberGraded(Verified), SuiteEnd(0)],
) == Unfinished({ state: { place: Ended, members: 1, graded: 1, worst: 0, exit: 0 } })
