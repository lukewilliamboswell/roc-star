import star.Model
import star.Solve

DomainTests := [].{}

Event : [Tick]

machine : Model.SymbolicMachine(Solve.Uint, Event)
machine = {
	vars: Solve.u8_in(0, 1),
	init: Solve.Uint.from_u8(0),
	same: |a, b| a.eq(b),
	choose: |c, a, b| Solve.if_else(c, a, b),
	share: |s| s.shared(),
	actions: [Model.symbolic_action(Tick, |s| s.lt(3), |s| s + 1)],
	rules: [Model.always("bounded", |s| s.lte(2))],
}

expect {
	ind = Model.prove_inductive(machine, { certify: Always })
	k_ind = Model.prove_k_inductive(machine, { max_k: 3, certify: Always })
	bmc = Model.bmc(machine, { depth: 3, certify: Always })
	match (ind, k_ind, bmc) {
		(Ok(NotInductive({ rule: "state domain", .. })), Ok(Violated({ depth: 2, rule: "state domain", .. })), Ok(Violated({ depth: 2, rule: "state domain", .. }))) => Bool.True
		_ => Bool.False
	}
}

rest_machine : U8 -> Model.SymbolicMachine(Solve.Uint, Solve.Uint)
rest_machine = |w| {
	vars: Solve.u8,
	init: Solve.Uint.from_u8(0),
	same: |a, b| a.eq(b),
	choose: |c, a, b| Solve.if_else(c, a, b),
	share: |s| s.shared(),
	actions: [
		Model.symbolic_action_with({
			event: Solve.map(Solve.u8, |x| x.minus_wrap(x)),
			guard: |s, _| s.eq(0),
			step: |_, ev| ev,
			progress_witness: Witness(|_| Solve.Uint.from_u8(w)),
		}),
	],
	rules: [Model.at_rest("never stop at zero", |s| s.neq(0))],
}

expect {
	ind = Model.prove_inductive(rest_machine(1), { certify: Always })
	k_ind = Model.prove_k_inductive(rest_machine(1), { max_k: 3, certify: Always })
	bmc = Model.bmc(rest_machine(1), { depth: 3, certify: Always })
	also_invalid = Model.bmc(rest_machine(0), { depth: 3, certify: Always })
	match (ind, k_ind, bmc, also_invalid) {
		(Err(UnsupportedEventDomain(0)), Err(UnsupportedEventDomain(0)), Err(UnsupportedEventDomain(0)), Err(UnsupportedEventDomain(0))) => Bool.True
		_ => Bool.False
	}
}

expect {
	m = {
		..machine,
		vars: Solve.u8,
		rules: [
			Model.sometimes("hit", |s| s.eq(0)),
			Model.step_sometimes("hit", |_| Solve.truth(Bool.False)),
		],
	}
	match Model.prove_inductive_detailed(m, { check_goals: CheckWithin(3) }) {
		Err(DuplicateRule("hit")) => Bool.True
		_ => Bool.False
	}
}

expect {
	c : Model.Machine(U8, Event)
	c = {
		init: 0,
		enabled: |s| if s < 3 {
			[Tick]
		} else {
			[]
		},
		step: |s, _| s + 1,
		rules: [Model.always("bounded", |s| s <= 2)],
	}
	check = Model.cross_check_explore({
		concrete: c,
		symbolic: machine,
		bridge: Model.unit_bridge(machine, Solve.Uint.from_u8),
		key: |s| s,
		depth: 6,
	})
	check == Disagreed({ trace: [Tick, Tick], discrepancy: StateOutsideDomain({ state: 2 }) })
}

expect {
	c : Model.Machine(U8, U8)
	c = {
		init: 0,
		enabled: |s| if s == 0 {
			[1, 2]
		} else {
			[]
		},
		step: |_, e| e,
		rules: [Model.always("bounded", |s| s <= 1)],
	}
	m = {
		..rest_machine(0),
		actions: [
			Model.symbolic_action_with({
				event: Solve.u8_in(1, 1),
				guard: |s, _| s.eq(0),
				step: |_, ev| ev,
			}),
		],
		rules: [Model.always("bounded", |s| s.lte(1))],
	}
	check = Model.cross_check_explore({
		concrete: c,
		symbolic: m,
		bridge: {
			lift_state: Solve.Uint.from_u8,
			lift_event: Solve.Uint.from_u8,
			action_index: |_| 0,
			probe_events: |_| [1, 2],
			require_matching_rules: Bool.True,
		},
		key: |s| s,
		depth: 5,
	})
	match (check, Model.prove_inductive(m, { certify: Always }), Model.replay(c, [2]).verdict) {
		(Disagreed({ trace: [], discrepancy: EventOutsideDomain({ state: 0, event: 2, index: 0 }) }), Ok(Proved(_)), Violated({ rule: "bounded" })) => Bool.True
		_ => Bool.False
	}
}

expect {
	m = {
		..machine,
		vars: Solve.u8,
		actions: [Model.symbolic_action(Tick, |s| s.eq(0), |s| s - 1)],
		rules: [Model.step_always("from zero", |tr| tr.before.eq(0))],
	}
	match (Model.prove_inductive(m, { certify: Always }), Model.bmc(m, { depth: 1, certify: Always })) {
		(Ok(StepCrashes({ origin: Step, .. })), Ok(Crashes({ depth: 1, .. }))) => Bool.True
		_ => Bool.False
	}
}

expect {
	m = {
		..machine,
		vars: Solve.u16,
		init: Solve.Uint.from_u8(255),
		actions: [Model.symbolic_action(Tick, |s| s.eq(255), |s| s + 1)],
		rules: [Model.always("nonneg", |s| s.gte(0))],
	}
	match (Model.prove_inductive(m, { certify: Always }), Model.prove_k_inductive(m, { max_k: 2, certify: Always }), Model.bmc(m, { depth: 1, certify: Always })) {
		(Err(WidthMismatch(_)), Err(WidthMismatch(_)), Err(WidthMismatch(_))) => Bool.True
		_ => Bool.False
	}
}

expect {
	m = { ..machine, vars: Solve.u8 }
	match (Model.prove_inductive(m, { certify: Always }), Model.prove_k_inductive(m, { max_k: 4, certify: Always })) {
		(Ok(NotInductive(_)), Ok(Violated({ depth: 3, rule: "bounded", trace: [Tick, Tick, Tick], states: _ }))) => Bool.True
		_ => Bool.False
	}
}

expect {
	m = { ..machine, vars: Solve.u8, same: |a, b| a.to_width_wrap(1).eq(b.to_width_wrap(1)) }
	c : Model.Machine(U8, Event)
	c = {
		init: 0,
		enabled: |s| if s < 3 {
			[Tick]
		} else {
			[]
		},
		step: |s, _| s + 1,
		rules: [Model.always("bounded", |s| s <= 2)],
	}
	check = Model.cross_check_explore({
		concrete: c,
		symbolic: m,
		bridge: Model.unit_bridge(m, Solve.Uint.from_u8),
		key: |s| s,
		depth: 6,
	})
	match (check, Model.prove_k_inductive(m, { max_k: 4, certify: Always }), Model.bmc(m, { depth: 3, certify: Always })) {
		(Disagreed({ discrepancy: HelperMismatch({ helper: Same, .. }), .. }), Ok(Violated({ depth: 3, .. })), Ok(Violated(_))) => Bool.True
		_ => Bool.False
	}
}

expect {
	m = { ..machine, vars: Solve.u8, rules: [Model.sometimes("impossible", |s| s.eq(7))] }
	match (Model.prove_inductive(m, { check_goals: CheckWithin(3) }), Model.prove_inductive_detailed(m, { check_goals: CheckWithin(3) }), Model.bmc(m, { depth: 1, check_goals: CheckWithin(3) }), Model.prove_k_inductive(m, { max_k: 2, check_goals: CheckWithin(3) })) {
		(Err(UnreachedGoal({ name: "impossible", depth: 3 })), Ok(res), Err(UnreachedGoal(_)), Err(UnreachedGoal(_))) => match res.goals {
			[{ name: "impossible", verdict: Unreached(_) }] => Bool.True
			_ => Bool.False
		}
		_ => Bool.False
	}
}

## A bounded state domain is legitimate when init and steps stay inside it.
expect {
	closed = { ..machine, actions: [Model.symbolic_action(Tick, |s| s.lt(1), |s| s + 1)] }
	bad_init = { ..closed, init: Solve.Uint.from_u8(2) }
	bad_vars = { ..closed, vars: Solve.map(Solve.u8, |x| x.minus_wrap(x)) }
	match (Model.prove_inductive(closed, {}), Model.prove_k_inductive(closed, { max_k: 2 }), Model.bmc(closed, { depth: 2 }), Model.prove_inductive(bad_init, {}), Model.prove_inductive(bad_vars, {})) {
		(Ok(Proved(_)), Ok(Proved(_)), Ok(Holds(_)), Err(InitialStateOutsideDomain), Err(UnsupportedStateDomain)) => Bool.True
		_ => Bool.False
	}
}

## Structural fields can be reordered. Duplicate and omitted fields lose coverage.
expect {
	ordered = Solve.domain(Solve.map2(Solve.u8, Solve.u16, |x, y| { a: y, b: x }))
	repeated = Solve.domain(Solve.map(Solve.u8, |x| { a: x, b: x }))
	dropped = Solve.domain(Solve.map2(Solve.u8, Solve.u8, |x, _| x))
	ordered.valid and !repeated.valid and !dropped.valid and (ordered.member)({ a: Solve.Uint.from_u16(1), b: Solve.Uint.from_u8(2) }).eval() == Ok(Bool.True)
}

## Evaluating an unused Boolean field can itself crash.
expect {
	m : Model.SymbolicMachine({ n : Solve.Uint, flag : Solve.Claim }, Event)
	m = {
		vars: { n: Solve.u8, flag: Solve.bool }.Solve,
		init: { n: Solve.Uint.from_u8(0), flag: Solve.truth(Bool.False) },
		same: |a, b| a.n.eq(b.n).both(a.flag.iff(b.flag)),
		choose: |_, a, _| a,
		share: |s| s,
		actions: [Model.symbolic_action(Tick, |s| s.n.eq(0), |s| { n: s.n, flag: (s.n - 1).eq(0) })],
		rules: [Model.always("always zero", |s| s.n.eq(0))],
	}
	match (Model.prove_inductive(m, {}), Model.bmc(m, { depth: 1 })) {
		(Ok(StepCrashes(_)), Ok(Crashes(_))) => Bool.True
		_ => Bool.False
	}
}

## Folding an action into the wrong state cannot suppress a counterexample.
expect {
	m = { ..machine, vars: Solve.u8, share: |_| Solve.Uint.from_u8(0) }
	match Model.bmc(m, { depth: 1 }) {
		Ok(Violated({ rule: "symbolic choose/share", .. })) => Bool.True
		_ => Bool.False
	}
}

## A witness with the wrong constructor cannot establish progress.
expect {
	m : Model.SymbolicMachine(Solve.Uint, [Set(Solve.Uint), Fake])
	m = {
		vars: Solve.u8,
		init: machine.init,
		same: machine.same,
		choose: machine.choose,
		share: machine.share,
		actions: [
			Model.symbolic_action_with({
				event: Solve.map(Solve.u8, |x| Set(x)),
				guard: |_, _| Solve.truth(Bool.True),
				step: |s, ev| match ev {
					Set(_) => s
					Fake => Solve.Uint.from_u8(1)
				},
				progress_witness: Witness(|_| Fake),
			}),
		],
		rules: [Model.at_rest("never stop", |_| Solve.truth(Bool.False))],
	}
	match Model.bmc(m, { depth: 1 }) {
		Ok(Deadlock({ depth: 0, .. })) => Bool.True
		_ => Bool.False
	}
}

## An untyped 255 would pass the rule at width 64 but wrap to zero at width 8.
expect {
	m = { ..machine, vars: Solve.u8, init: Solve.num(255), rules: [Model.always("nonzero", |s| s.plus_wrap(1).gt(0))] }
	match Model.prove_inductive(m, {}) {
		Err(InitialStateOutsideDomain) => Bool.True
		_ => Bool.False
	}
}

## An untyped action must not borrow its sibling's width. A noncanonical
## choose that is semantically correct still passes the guarded check.
expect {
	typed = Model.symbolic_action(Tick, |s| s.eq(0), |s| s + 1)
	untyped = Model.symbolic_action(Tick, |s| s.eq(0), |_| Solve.num(0))
	mixed = { ..machine, actions: [typed, untyped] }
	reset = Model.symbolic_action(Tick, |s| s.eq(0), |_| Solve.Uint.from_u8(0))
	valid = { ..machine, actions: [typed, reset], choose: |c, a, b| Solve.if_else(c.not(), b, a) }
	bad = { ..valid, choose: |_, a, _| a }
	match (Model.bmc(mixed, { depth: 1 }), Model.bmc(valid, { depth: 1 }), Model.bmc(bad, { depth: 1 })) {
		(Ok(Violated({ rule: "state domain", .. })), Ok(Holds(_)), Ok(Violated({ rule: "symbolic choose/share", .. }))) => Bool.True
		_ => Bool.False
	}
}
