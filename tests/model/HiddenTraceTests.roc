import star.Model

## Recorded runs with steps that the recorder could not see.
HiddenTraceTests := [].{}

## A link that holds one message at a time and may lose it. The sender knows
## of a loss only because no answer comes, and sends the message again.
Event : [Send(U64), Deliver(U64), Lose(U64)]

State : { held : List(U64), delivered : List(U64) }

link : Model.Machine(State, Event)
link = {
	init: { held: [], delivered: [] },
	enabled: |_| [],
	step: |state, event| match event {
		Send(id) => { ..state, held: state.held.append(id) }
		Deliver(id) => { held: state.held.drop_if(|one| one == id), delivered: state.delivered.append(id) }
		Lose(id) => { ..state, held: state.held.drop_if(|one| one == id) }
	},
	rules: [
		Model.always("a message is delivered once", |state| state.delivered.all(|id| state.delivered.count_if(|one| one == id) == 1)),
		Model.sometimes("a message is delivered", |state| !state.delivered.is_empty()),
		Model.step_sometimes(
			"a message is lost",
			|{ before: _, event, after: _ }| match event {
				Lose(_) => Bool.True
				_ => Bool.False
			},
		),
	],
}

allows : State, Event -> Try({}, Str)
allows = |state, event| match event {
	Send(_) => if (state.held.is_empty()) Ok({}) else Err("the link is full")
	Deliver(id) => if (state.held.contains(id)) Ok({}) else Err("the link does not hold ${id.to_str()}")
	Lose(_) => Err("a loss is never recorded")
}

finished : State -> Bool
finished = |state| state.held.is_empty()

losses : Model.Hidden(State, Event)
losses = Model.hidden_steps({ events: |state| state.held.map(|id| Lose(id)) })

check : Model.Hidden(State, Event), List(Event) -> Model.HiddenVerdict(State, Event)
check = |hidden, events| Model.check_trace_hidden(link, { allows, finished, hidden }, events)

full_link : U64, U64 -> Model.TraceVerdict(State, Event)
full_link = |at, id| Refused({ at, event: Send(id), state: { held: [1], delivered: [] }, why: "the link is full" })

# A run that lost nothing needs no hidden step, whether or not a loss is hidden.
expect match check(losses, [Send(1), Deliver(1)]) {
	Explained({ hidden_steps: 0, states: 1, reached: ["a message is delivered"], without: Accepted(_), .. }) => Bool.True
	_ => Bool.False
}
expect match check(AllRecorded, [Send(1), Deliver(1)]) {
	Explained({ hidden_steps: 0, .. }) => Bool.True
	_ => Bool.False
}

# A loss that nobody recorded: refused as it stands, and explained by one
# hidden step. The verdict keeps what the recording alone would have got.
expect check(AllRecorded, [Send(1), Send(1), Deliver(1)]) == Refuted({ verdict: full_link(1, 1), states: 1 })
expect check(losses, [Send(1), Send(1), Deliver(1)]) == Explained({
	hidden_steps: 1,
	states: 2,
	state: { held: [], delivered: [1] },
	reached: ["a message is delivered", "a message is lost"],
	unreached: [],
	without: full_link(1, 1),
})

# The number is the fewest that any explanation needs.
expect match check(losses, [Send(1), Send(1), Send(1), Deliver(1), Send(2)]) {
	Explained({ hidden_steps: 3, .. }) => Bool.True
	_ => Bool.False
}

# A loss excuses neither a second delivery nor one of a message never sent.
expect match check(losses, [Send(1), Send(1), Deliver(1), Send(1), Deliver(1)]) {
	Refuted({ verdict: Violated({ rule: "a message is delivered once", at: 4, event: Deliver(1), .. }), .. }) => Bool.True
	_ => Bool.False
}
expect match check(losses, [Send(1), Send(1), Deliver(2)]) {
	Refuted({ verdict: Refused({ at: 2, event: Deliver(2), why: "the link does not hold 2", state: { held: [1], delivered: [] } }), states: 2 }) => Bool.True
	_ => Bool.False
}

# No event and no hidden step can mend a start state that breaks a rule.
expect match Model.check_trace_hidden({ ..link, rules: [Model.always("never", |_| Bool.False)] }, { allows, finished, hidden: losses }, [Send(1)]) {
	Refuted({ verdict: ViolatedAtStart(_), .. }) => Bool.True
	_ => Bool.False
}

## A count that a hidden `Leap` moves and a recorded `See` reads.
count : List(Model.Rule(U64, [See(U64), Leap(U64)], Bool)) -> Model.Machine(U64, [See(U64), Leap(U64)])
count = |rules| {
	init: 0,
	enabled: |_| [],
	step: |state, event| match event {
		See(_) => state
		Leap(by) => state + by
	},
	rules,
}

seen : List(Model.Rule(U64, [See(U64), Leap(U64)], Bool)), Model.Hidden(U64, [See(U64), Leap(U64)]), U64 -> Model.HiddenVerdict(U64, [See(U64), Leap(U64)])
seen = |rules, hidden, wanted| Model.check_trace_hidden(
	count(rules),
	{
		allows: |state, event| if (event == See(state)) Ok({}) else Err("the count is ${state.to_str()}"),
		finished: |_| Bool.True,
		hidden,
	},
	[See(wanted)],
)

upto : U64, List(U64) -> (U64 -> List([See(U64), Leap(U64)]))
upto = |top, sizes| |state| if (state < top) sizes.map(|by| Leap(by)) else []

# A rule broken on one way and kept on another: 0, 1, 2, 3 breaks "never two",
# and 0, 1, 3 does not. The run may have gone the second way.
expect match seen([Model.always("never two", |state| state != 2)], Model.hidden_steps({ events: upto(3, [1, 2]) }), 3) {
	Explained({ hidden_steps: 2, .. }) => Bool.True
	_ => Bool.False
}

# When every way breaks a rule, no explanation is left.
expect match seen([Model.always("never two", |state| state != 2)], Model.hidden_steps({ events: upto(3, [1]) }), 3) {
	Refuted({ verdict: Refused({ state: 0, .. }), states: 2 }) => Bool.True
	_ => Bool.False
}

# 0 to 4 in two steps of 2 or in four of 1. A goal that only some of the
# shortest ways reach is not reached: 0, 1, 3 and 0, 2, 3 are both of length 2.
expect match seen([], Model.hidden_steps({ events: upto(4, [1, 2]) }), 4) {
	Explained({ hidden_steps: 2, .. }) => Bool.True
	_ => Bool.False
}
expect match seen([Model.sometimes("one", |state| state == 1), Model.sometimes("three", |state| state == 3)], Model.hidden_steps({ events: upto(3, [1, 2]) }), 3) {
	Explained({ hidden_steps: 2, reached: ["three"], unreached: ["one"], .. }) => Bool.True
	_ => Bool.False
}

# A limit leaves the run undecided, also when an explanation was found on the
# way to it. At exactly the limit nothing was left out.
always_more : Model.Hidden(U64, [See(U64), Leap(U64)])
always_more = Model.hidden_steps({ events: |_| [Leap(1)] })

expect seen([], always_more, 3) == Undecided({ at: 0, limit: MaxSteps(10) })
expect seen([], Model.hidden_steps({ events: |_| [Leap(1)], max_states: 5 }), 3) == Undecided({ at: 0, limit: MaxStates(5) })
expect seen([], Model.hidden_steps({ events: upto(3, [1]), max_steps: 2 }), 3) == Undecided({ at: 0, limit: MaxSteps(2) })
expect seen([], Model.hidden_steps({ events: upto(3, [1]), max_states: 3 }), 3) == Undecided({ at: 0, limit: MaxStates(3) })
expect match seen([], Model.hidden_steps({ events: upto(3, [1]), max_steps: 3, max_states: 4 }), 3) {
	Explained({ hidden_steps: 3, states: 4, .. }) => Bool.True
	_ => Bool.False
}

# A run that needs no hidden step reaches no limit.
expect match seen([], always_more, 0) {
	Explained({ hidden_steps: 0, .. }) => Bool.True
	_ => Bool.False
}

# A hidden step that changes nothing is no way forward.
expect match seen([], Model.hidden_steps({ events: |_| [Leap(0)] }), 1) {
	Refuted({ states: 1, .. }) => Bool.True
	_ => Bool.False
}
