import star.Model

## Searches in which nothing happened. A rule that holds because no step was
## taken, or because its trigger never held, was not tested, so the verdict is
## `Vacuous` and not `Holds`. Each machine here has a twin that is tested.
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

answered : Model.Rule(U64, Event, Bool)
answered = Model.leads_to("a sent message is answered", |state| state == 1, |state| state == 2)

misspelt : Model.Rule(U64, Event, Bool)
misspelt = Model.leads_to("a lost message is sent again", |state| state == 7, |state| state == 1)

whole : U64 -> U64
whole = |state| state

search : Model.Machine(U64, Event), U64 -> Model.Report(Event)
search = |machine, depth| Model.explore(machine, { depth, key: whole })

# No event is ever enabled.
expect Model.check(exchange, { depth: 9 }).verdict == Holds(Exhausted)
expect Model.check(silent, { depth: 9 }) == { verdict: Vacuous({ reason: NoStep }), states: 1, depth: 0 }
expect Model.explain(search(silent, 9)) == "Vacuous: no event is enabled in `init`, so no step was taken and nothing was tested. Check `init` and `enabled`."

# A trigger that no reachable state meets. The reason names every such rule.
expect Model.check(ruled([answered]), { depth: 9 }).verdict == Holds(Exhausted)
expect Model.check(ruled([answered, misspelt]), { depth: 9 }).verdict == Vacuous({ reason: NeverTriggered(["a lost message is sent again"]) })

# A trigger whose response holds in the same state did hold.
expect Model.check(ruled([Model.leads_to("an answer is an answer", |state| state == 2, |state| state == 2)]), { depth: 9 }).verdict == Holds(Exhausted)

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

# A broken rule and a missed goal both say more than an unmet trigger.
expect Model.check(ruled([misspelt, Model.always("at most one", |state| state <= 1)]), { depth: 9 }).verdict == Violated({ rule: "at most one", trace: [Send, Ack] })
expect Model.check(ruled([misspelt, Model.sometimes("reaches nine", |state| state == 9)]), { depth: 9 }).verdict == Unreached({ rule: "reaches nine", extent: Exhausted })
expect Model.check({ ..silent, rules: [Model.at_rest("never stops", |_| Bool.False)] }, { depth: 9 }).verdict == Deadlock({ rule: "never stops", trace: [] })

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

# A mutant that leaves the rules nothing to test is neither killed nor
# survived, and the report names it.
expect {
	mutants = [{ name: "never enabled", machine: silent }]
	report = Model.check_mutants(exchange, mutants, { depth: 9, key: whole })
	report.baseline_ok
		and !report.all_killed
		and report.killed == 0
		and report.survived == []
		and report.results.map(|result| result.outcome) == [Vacuous({ reason: NoStep })]
		and Model.mutant_trace(report, "never enabled") == Err(Inconclusive)
		and Model.explain_mutants(report).contains("nothing happened that the rules could test: \"never enabled\"")
}
expect !Model.check_mutants(silent, [{ name: "same", machine: exchange }], { depth: 9, key: whole }).baseline_ok
