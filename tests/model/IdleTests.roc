import star.Model

## Searches in which nothing happened. A rule that holds because no step was
## taken, or because its trigger never held, was not tested. Each machine here
## has a twin that is tested.
IdleTests := [].{}

Event : [Send, Ack, Wrap]

## A message that waits for its answer: 0 is idle, 1 waits, 2 is answered.
exchange : Model.Machine(U64, Event)
exchange = {
	init: 0,
	enabled: |state| if (state == 0) [Send] else if (state == 1) [Ack] else [Wrap],
	step: |state, event| match event {
		Send => state + 1
		Ack => state + 1
		Wrap => 0
	},
	rules: [Model.always("at most two", |state| state <= 2)],
}

ruled : List(Model.Rule(U64, Event, Bool)) -> Model.Machine(U64, Event)
ruled = |rules| { ..exchange, rules }

silent : Model.Machine(U64, Event)
silent = { ..exchange, enabled: |_| [] }

whole : U64 -> U64
whole = |state| state

search : Model.Machine(U64, Event), U64 -> Model.Report(Event)
search = |machine, depth| Model.explore(machine, { depth, key: whole })

# What an incomplete search did not see may still happen, so it stays bounded.
expect {
	late = Model.leads_to("an answer is followed by a wrap", |state| state == 2, |state| state == 0)
	report = search(ruled([late]), 1)
	report.verdict == Holds(Bounded)
		and report.untriggered == ["an answer is followed by a wrap"]
		and Model.explain(report).ends_with("The trigger of \"an answer is followed by a wrap\" never held, so nothing had to follow.")
}
expect {
	report = search(exchange, 0)
	report.verdict == Holds(Bounded) and report.steps == 0 and Model.explain(report).ends_with("No step was taken, so nothing was tested.")
}

# A machine that can stop for good passes without an `at_rest` rule, and the
# report holds a shortest way there.
jams : Model.Machine(U64, Event)
jams = { ..exchange, enabled: |state| if (state == 0) [Send] else if (state == 1) [Ack] else [] }

expect search(exchange, 9).resting == NoneSeen
expect {
	report = search(jams, 9)
	report.verdict == Holds(Exhausted) and report.resting == After([Send, Ack])
}
expect Model.check({ ..jams, rules: [Model.at_rest("stops when idle", |state| state == 0)] }, { depth: 9 }).verdict == Deadlock({ rule: "stops when idle", trace: [Send, Ack] })

# Steps that a key cannot tell apart are still steps.
expect Model.explore(exchange, { depth: 9, key: |_| 0.U64, key_mode: AssumeSymmetry }).resting == NoneSeen
