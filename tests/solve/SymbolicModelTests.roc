## Tests of `Model`'s symbolic verification engines (`prove_inductive`, `bmc`,
## `prove_k_inductive`, `find_goal`, and symbolic suite targets) backed by `Solve`.
import star.Model
import star.Solve
import star.Target

SymbolicModelTests := [].{}

# ===========================================================================
# Case Study 1: Symbolic Sliding-Window Protocol (`u16` induction + `u64` BMC/goals)
# ===========================================================================

WindowState(n) : { acked : n, got : n, sent : n }

WindowEvent : [Send, Receive, Ack]

window_bound : U64
window_bound = 4

## Shared unannotated arithmetic helper for concrete `U64` and symbolic `Solve.Uint`.
bump_sent = |s| { acked: s.acked, got: s.got, sent: s.sent + 1 }

bump_got = |s| { acked: s.acked, got: s.got + 1, sent: s.sent }

bump_acked = |s| { acked: s.acked + 1, got: s.got, sent: s.sent }

compile_window_step : Solve.Vars(WindowState(Solve.Uint)), WindowEvent, Str -> (WindowState(Solve.Uint) -> WindowState(Solve.Uint))
compile_window_step = |vars, ev, src| match Model.symbolic_step(vars, Solve.pure(ev), src) {
	Ok(step_fn) => |s| step_fn(s, ev)
	Err(InvalidRule(msg)) => crash "window step failed to compile: ${msg}"
}

WindowSpec : {
	vars : Solve.Vars(WindowState(Solve.Uint)),
	init : WindowState(Solve.Uint),
	safe_send : Model.SymbolicAction(WindowState(Solve.Uint), WindowEvent),
	overflow_send : Model.SymbolicAction(WindowState(Solve.Uint), WindowEvent),
	off_by_one_send : Model.SymbolicAction(WindowState(Solve.Uint), WindowEvent),
	weak_rules : List(Model.Rule(WindowState(Solve.Uint), WindowEvent, Solve.Claim)),
	strong_rules : List(Model.Rule(WindowState(Solve.Uint), WindowEvent, Solve.Claim)),
}

mk_window_spec : Solve.Vars(Solve.Uint), Solve.Uint, U64, U8, U8 -> WindowSpec
mk_window_spec = |uint_var, zero, highest, wire_bits, full_bits| {
	bound_num = Solve.num(window_bound)
	highest_num = Solve.num(highest)
	{
		vars: { acked: uint_var, got: uint_var, sent: uint_var }.Solve,
		init: { acked: zero, got: zero, sent: zero },
		safe_send: Model.symbolic_action(
			Send,
			|s| Solve.all([s.sent.gte(s.acked), (s.sent - s.acked).lt(bound_num), s.sent.lt(highest_num)]),
			bump_sent,
		),

		## Bug 1a: naive guard `sent < acked + bound` overflows near `highest`.
		overflow_send: Model.symbolic_action(
			Send,
			|s| s.sent.lt(s.acked + bound_num),
			bump_sent,
		),

		## Bug 1b: off-by-one guard `sent - acked <= bound` allows `bound + 1` in flight.
		off_by_one_send: Model.symbolic_action(
			Send,
			|s| Solve.all([s.sent.gte(s.acked), (s.sent - s.acked).lte(bound_num), s.sent.lt(highest_num)]),
			bump_sent,
		),
		weak_rules: [
			Model.always("window bounded", |s| s.sent.gte(s.acked).both((s.sent - s.acked).lte(bound_num))),
		],
		strong_rules: [
			Model.always("acked <= got", |s| s.acked.lte(s.got)),
			Model.always("got <= sent", |s| s.got.lte(s.sent)),
			Model.always("window bounded", |s| (s.sent - s.acked).lte(bound_num)),
			Model.always(
				"wire outstanding count matches true count",
				|s| s.sent.to_width_wrap(wire_bits).minus_wrap(s.acked.to_width_wrap(wire_bits)).to_width(full_bits).eq(s.sent - s.acked),
			),
			Model.step_always("acked never decreases", |{ before, event: _, after }| before.acked.lte(after.acked)),
			Model.step_always(
				"only Ack advances acked",
				|{ before, event, after }| if event == Ack {
					after.acked.eq(before.acked + 1)
				} else {
					after.acked.eq(before.acked)
				},
			),
			Model.sometimes("window is full", |s| (s.sent - s.acked).eq(bound_num)),
			Model.step_sometimes("first ack after receive", |{ before, event, after: _ }| Solve.truth(event == Ack).both(before.acked.eq(0))),
		],
	}
}

mk_window : WindowSpec, Model.SymbolicAction(WindowState(Solve.Uint), WindowEvent), List(Model.Rule(WindowState(Solve.Uint), WindowEvent, Solve.Claim)) -> Model.SymbolicMachine(WindowState(Solve.Uint), WindowEvent)
mk_window = |spec, send_act, rules| Model.auto_symbolic_machine({
	vars: spec.vars,
	init: spec.init,
	actions: [
		send_act,
		Model.symbolic_action(Receive, |s| s.got.lt(s.sent), compile_window_step(spec.vars, Receive, "got' = got + 1")),
		Model.symbolic_action(Ack, |s| s.acked.lt(s.got), compile_window_step(spec.vars, Ack, "acked' = acked + 1")),
	],
	rules,
})

concrete_off_by_one_window : Model.Machine(WindowState(U64), WindowEvent)
concrete_off_by_one_window = {
	init: { acked: 0, got: 0, sent: 0 },
	enabled: |s| {
		var $evs = []
		if s.sent >= s.acked and s.sent - s.acked <= window_bound and s.sent < U64.highest {
			$evs = $evs.append(Send)
		}
		if s.got < s.sent {
			$evs = $evs.append(Receive)
		}
		if s.acked < s.got {
			$evs = $evs.append(Ack)
		}
		$evs
	},
	step: |s, ev| match ev {
		Send => bump_sent(s)
		Receive => bump_got(s)
		Ack => bump_acked(s)
	},
	rules: [
		Model.always("acked <= got", |s| s.acked <= s.got),
		Model.always("got <= sent", |s| s.got <= s.sent),
		Model.always("window bounded", |s| s.sent - s.acked <= window_bound),
		Model.sometimes("window is full", |s| s.sent - s.acked == window_bound),
	],
}

## Sliding window: 16-bit (2^48 states) weak induction failure, full inductive proof, and guard overflow.
expect {
	w16 = mk_window_spec(Solve.u16, Solve.Uint.from_u16(0), 65_535, 8, 16)
	not_inductive_ok = match Model.prove_inductive(mk_window(w16, w16.safe_send, w16.weak_rules), { budget: 100_000 }) {
		Ok(NotInductive({ rule, state, event })) =>
			rule == "window bounded" and event == Ack and state.got.value() > state.sent.value()
		_ => Bool.False
	}
	proved_ok = match Model.prove_inductive(mk_window(w16, w16.safe_send, w16.strong_rules), { budget: 100_000 }) {
		Ok(Proved({ actions_checked: 3, .. })) => Bool.True
		_ => Bool.False
	}
	overflow_ok = match Model.prove_inductive(mk_window(w16, w16.overflow_send, w16.strong_rules), { budget: 100_000 }) {
		Ok(StepCrashes({ origin: Guard, state, event: Send })) =>
			state.acked.value() > 65_535 - window_bound
		_ => Bool.False
	}
	not_inductive_ok and proved_ok and overflow_ok
}

## Sliding window: 64-bit (2^192 states) BMC counterexample + `Model.replay` and goal synthesis.
expect {
	w64 = mk_window_spec(Solve.u64, Solve.Uint.from_u64(0), U64.highest, 16, 64)
	bmc_bug_ok = match Model.bmc(mk_window(w64, w64.off_by_one_send, w64.strong_rules), { depth: 6, budget: 100_000 }) {
		Ok(Violated({ depth: 5, rule: "window bounded", trace, states })) =>
			trace == List.repeat(Send, 5) and states.len() == 6 and Model.replay(concrete_off_by_one_window, trace).verdict == Violated({ rule: "window bounded" })
		_ => Bool.False
	}
	bmc_holds_ok = match Model.bmc(mk_window(w64, w64.safe_send, w64.strong_rules), { depth: 4, budget: 100_000 }) {
		Ok(Holds({ depth: 4, longest_run: 4, effort: _ })) => Bool.True
		_ => Bool.False
	}
	goal_state_ok = match Model.find_goal(mk_window(w64, w64.safe_send, w64.strong_rules), "window is full", { depth: 6, budget: 100_000 }) {
		Ok(Reached({ depth: 4, trace, states: _ })) =>
			trace == List.repeat(Send, 4) and Model.replay(concrete_off_by_one_window, trace).reached == ["window is full"]
		_ => Bool.False
	}
	goal_step_ok = match Model.find_goal(mk_window(w64, w64.safe_send, w64.strong_rules), "first ack after receive", { depth: 5, budget: 100_000 }) {
		Ok(Reached({ depth: 3, trace: [Send, Receive, Ack], states })) => states.len() == 4
		_ => Bool.False
	}
	goal_zero_ok = Model.find_goal(mk_window(w64, w64.safe_send, w64.strong_rules), "first ack after receive", { depth: 0 }) == Ok(Unreached({ depth: 0 }))
	goal_missing_ok = Model.find_goal(mk_window(w64, w64.safe_send, w64.strong_rules), "does not exist", { depth: 5 }) == Ok(NoSuchGoal)
	bmc_bug_ok and bmc_holds_ok and goal_state_ok and goal_step_ok and goal_zero_ok and goal_missing_ok
}

# ===========================================================================
# Case Study 2: 16-bit Wrapping SPSC Ring Buffer (with `at_rest` deadlock check)
# ===========================================================================

RingState : { head : Solve.Uint, tail : Solve.Uint }

RingEvent : [Push, Pop]

ring_cap : U64
ring_cap = 16

ring_machine : Model.SymbolicAction(RingState, RingEvent), Model.SymbolicAction(RingState, RingEvent) -> Model.SymbolicMachine(RingState, RingEvent)
ring_machine = |push_act, pop_act| {
	vars: { head: Solve.u16, tail: Solve.u16 }.Solve,
	init: { head: Solve.Uint.from_u16(0), tail: Solve.Uint.from_u16(0) },
	same: |a, b| a.head.eq(b.head).both(a.tail.eq(b.tail)),
	choose: |c, a, b| { head: Solve.if_else(c, a.head, b.head), tail: Solve.if_else(c, a.tail, b.tail) },
	share: |s| { head: s.head.shared(), tail: s.tail.shared() },
	actions: [push_act, pop_act],
	rules: [
		Model.always("occupancy never exceeds capacity", |s| s.tail.minus_wrap(s.head).lte(Solve.num(ring_cap))),
		Model.step_always(
			"push/pop changes occupancy by 1",
			|{ before, event, after }| match event {
				Push => after.tail.minus_wrap(after.head).eq(before.tail.minus_wrap(before.head) + 1)
				Pop => (after.tail.minus_wrap(after.head) + 1).eq(before.tail.minus_wrap(before.head))
			},
		),
		Model.at_rest("ring buffer never deadlocks", |_| Solve.truth(Bool.False)),
	],
}

good_push : Model.SymbolicAction(RingState, RingEvent)
good_push = Model.symbolic_action(
	Push,
	|s| s.tail.minus_wrap(s.head).lt(Solve.num(ring_cap)),
	|s| { head: s.head, tail: s.tail.plus_wrap(1) },
)

good_pop : Model.SymbolicAction(RingState, RingEvent)
good_pop = Model.symbolic_action(
	Pop,
	|s| s.head.neq(s.tail),
	|s| { head: s.head.plus_wrap(1), tail: s.tail },
)

checked_sub_push : Model.SymbolicAction(RingState, RingEvent)
checked_sub_push = Model.symbolic_action(
	Push,
	|s| (s.tail - s.head).lt(Solve.num(ring_cap)),
	|s| { head: s.head, tail: s.tail.plus_wrap(1) },
)

stuck_push : Model.SymbolicAction(RingState, RingEvent)
stuck_push = Model.symbolic_action(
	Push,
	|s| s.tail.minus_wrap(s.head).lt(1),
	|s| { head: s.head, tail: s.tail.plus_wrap(1) },
)

stuck_pop : Model.SymbolicAction(RingState, RingEvent)
stuck_pop = Model.symbolic_action(
	Pop,
	|s| s.tail.minus_wrap(s.head).gt(1),
	|s| { head: s.head.plus_wrap(1), tail: s.tail },
)

## Wrapping SPSC ring buffer: proved safe + deadlock-free, wrap bug caught, deadlock caught.
expect {
	ring_proved = match Model.prove_inductive(ring_machine(good_push, good_pop), { budget: 100_000, certify: Auto }) {
		Ok(Proved({ actions_checked: 2, .. })) => Bool.True
		_ => Bool.False
	}
	ring_wrap_crash = match Model.prove_inductive(ring_machine(checked_sub_push, good_pop), { budget: 100_000 }) {
		Ok(StepCrashes({ origin: Guard, state, event: Push })) =>
			state.head.value() > state.tail.value() and state.tail.value().to_u16_wrap().minus_wrap(state.head.value().to_u16_wrap()) <= 16
		_ => Bool.False
	}
	ring_stuck = match Model.prove_inductive(ring_machine(stuck_push, stuck_pop), { budget: 100_000 }) {
		Ok(Stuck({ rule: "ring buffer never deadlocks", state })) =>
			state.tail.value().to_u16_wrap().minus_wrap(state.head.value().to_u16_wrap()) == 1
		_ => Bool.False
	}
	ring_bmc_deadlock = match Model.bmc(ring_machine(stuck_push, stuck_pop), { depth: 3, budget: 100_000 }) {
		Ok(Deadlock({ depth: 1, rule: "ring buffer never deadlocks", trace: [Push], states })) =>
			states.len() == 2
		_ => Bool.False
	}
	ring_proved and ring_wrap_crash and ring_stuck and ring_bmc_deadlock
}

# ===========================================================================
# Case Study 3: 64-bit 2-Stage Pipeline (k-Step Induction + Parameterized Event)
# ===========================================================================

PipeState : { stage1 : Solve.Uint, stage2 : Solve.Uint }

PipeEvent : [Load(Solve.Uint), Shift]

pipe_limit : U64
pipe_limit = 1_000

pipe_machine : U64 -> Model.SymbolicMachine(PipeState, PipeEvent)
pipe_machine = |entry_bound| {
	vars: { stage1: Solve.u64, stage2: Solve.u64 }.Solve,
	init: { stage1: Solve.Uint.from_u64(0), stage2: Solve.Uint.from_u64(0) },
	same: |a, b| a.stage1.eq(b.stage1).both(a.stage2.eq(b.stage2)),
	choose: |c, a, b| { stage1: Solve.if_else(c, a.stage1, b.stage1), stage2: Solve.if_else(c, a.stage2, b.stage2) },
	share: |s| { stage1: s.stage1.shared(), stage2: s.stage2.shared() },
	actions: [
		Model.symbolic_action_with({
			event: Solve.map(Solve.u64, |v| Load(v)),
			guard: |_, ev| match ev {
				Load(v) => v.lte(Solve.num(entry_bound))
				Shift => Solve.truth(Bool.False)
			},
			step: |s, ev| match ev {
				Load(v) => { stage1: v, stage2: s.stage2 }
				Shift => s
			},
		}),
		Model.symbolic_action(
			Shift,
			|_| Solve.truth(Bool.True),
			|s| { stage1: Solve.Uint.from_u64(0), stage2: s.stage1 },
		),
	],
	rules: [
		# Deliberately ONLY the output safety invariant — no auxiliary `stage1 <= 1000`.
		Model.always("output stays within limit", |s| s.stage2.lte(Solve.num(pipe_limit))),
	],
}

## 64-bit 2-stage pipeline: 1-step fails, k-induction proves automatically at k = 2, buggy bound fails at depth 2.
expect {
	one_step_fails = match Model.prove_inductive(pipe_machine(pipe_limit), { budget: 100_000 }) {
		Ok(NotInductive({ rule: "output stays within limit", state, event: Shift })) =>
			state.stage1.value() > pipe_limit and state.stage2.value() <= pipe_limit
		_ => Bool.False
	}
	k_ind_proved = match Model.prove_k_inductive(pipe_machine(pipe_limit), { max_k: 4, budget: 100_000, certify: Auto }) {
		Ok(Proved({ k: 2, .. })) => Bool.True
		_ => Bool.False
	}
	buggy_bmc = match Model.prove_k_inductive(pipe_machine(pipe_limit + 1), { max_k: 4, budget: 100_000 }) {
		Ok(Violated({ depth: 2, rule: "output stays within limit", trace: [Load(v), Shift], states: _ })) =>
			v.value() == 1_001
		_ => Bool.False
	}
	one_step_fails and k_ind_proved and buggy_bmc
}

# ===========================================================================
# Round-3 Soundness Contracts, Edge Cases, & Suite Targets
# ===========================================================================

TinyEvent : [Inc(Solve.Uint), Reset]

PairEvent : [Pair(Solve.Uint, Solve.Uint), Noop]

tiny_machine : List(Model.SymbolicAction(Solve.Uint, TinyEvent)), List(Model.Rule(Solve.Uint, TinyEvent, Solve.Claim)) -> Model.SymbolicMachine(Solve.Uint, TinyEvent)
tiny_machine = |actions, rules| {
	vars: Solve.u8,
	init: Solve.Uint.from_u8(0),
	same: |a, b| a.eq(b),
	choose: |c, a, b| Solve.if_else(c, a, b),
	share: |s| s.shared(),
	actions,
	rules,
}

## Reject unsupported temporal/fairness rules explicitly across all 4 engines.
expect {
	r1 = Model.prove_inductive(tiny_machine([], [Model.always_reachable("reach0", |s| s.eq(0))]), {}) == Err(UnsupportedRule({ name: "reach0", kind: "always_reachable" }))
	r2 = Model.bmc(tiny_machine([], [Model.eventually("ev", |s| s.eq(1))]), { depth: 2 }) == Err(UnsupportedRule({ name: "ev", kind: "eventually" }))
	r3 = Model.prove_k_inductive(tiny_machine([], [Model.leads_to("lt", |s| s.eq(0), |s| s.eq(1))]), { max_k: 2 }) == Err(UnsupportedRule({ name: "lt", kind: "leads_to" }))
	r4 = Model.find_goal(tiny_machine([], [Model.weakly_fair("wf", |_| Solve.truth(Bool.True))]), "wf", { depth: 2 }) == Err(UnsupportedRule({ name: "wf", kind: "weakly_fair" }))
	r5 = Model.prove_inductive(tiny_machine([], [Model.strongly_fair("sf", |_| Solve.truth(Bool.True)), Model.always("ok", |s| s.lte(10))]), {}) == Err(UnsupportedRule({ name: "sf", kind: "strongly_fair" }))
	r1 and r2 and r3 and r4 and r5
}

## Parameterized `at_rest` soundness: missing witness, unit-with-free-vars, and bounded payload decls.
expect {
	no_witness_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => d.gt(0).both((s.to_width(16) + d.to_width(16)).lte(10))
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
	})
	unit_with_free = {
		event: Solve.map(Solve.u8, |d| Inc(d)),
		is_unit: Bool.True,
		guard: |_, _| Solve.truth(Bool.True),
		step: |s, _| s,
		progress_witness: None,
	}
	bounded_inc_hi = Model.symbolic_action_with({
		event: Solve.map(Solve.u8_in(0, 100), |d| Inc(d)),
		guard: |s, _| s.lt(10),
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	bounded_inc_tight = Model.symbolic_action_with({
		event: Solve.map(Solve.u8_in(0, 15), |d| Inc(d)),
		guard: |s, _| s.lt(10),
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	bounded_inc_lo = Model.symbolic_action_with({
		event: Solve.map(Solve.u8_in(1, 255), |d| Inc(d)),
		guard: |s, _| s.lt(10),
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	rest_rule = [Model.at_rest("never stops", |_| Solve.truth(Bool.False))]
	Model.prove_inductive(tiny_machine([no_witness_inc], rest_rule), {}) == Err(ParameterizedAtRest(0))
		and Model.prove_inductive(tiny_machine([unit_with_free], []), {}) == Err(ParameterizedAtRest(0))
		and Model.prove_inductive(tiny_machine([bounded_inc_hi], rest_rule), {}) == Err(ParameterizedBoundedEvent(0))
		and Model.prove_inductive(tiny_machine([bounded_inc_tight], rest_rule), {}) == Err(ParameterizedBoundedEvent(0))
		and Model.prove_inductive(tiny_machine([bounded_inc_lo], rest_rule), {}) == Err(ParameterizedBoundedEvent(0))
}

## Sound Skolem `progress_witness` + `confirm_at_rest`: strong proof, weak-witness confirmation, and genuine deadlock.
expect {
	strong_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => d.eq(1).both(s.lt(5))
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	reset_at_5 = Model.symbolic_action(Reset, |s| s.eq(5), |_| Solve.Uint.from_u8(0))
	strong_m = tiny_machine(
		[strong_inc, reset_at_5],
		[Model.always("bounded", |s| s.lte(5)), Model.at_rest("never stops", |_| Solve.truth(Bool.False))],
	)
	strong_ok = match Model.prove_inductive(strong_m, {}) {
		Ok(Proved({ actions_checked: 2, .. })) => Bool.True
		_ => Bool.False
	}

	# Weak witness guesses 0 (fails `d == 1`), triggering `WeakProgressWitness` across Base and Step.
	weak_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |_, ev| match ev {
			Inc(d) => d.eq(1)
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(0))),
	})
	weak_m = tiny_machine([weak_inc], [Model.at_rest("never stops", |_| Solve.truth(Bool.False))])
	weak_ind = match Model.prove_inductive(weak_m, {}) {
		Ok(WeakProgressWitness({ action_index: 0, state: _, missed_event: Inc(ev) })) => ev.value() == 1
		_ => Bool.False
	}
	weak_bmc = match Model.bmc(weak_m, { depth: 1 }) {
		Ok(WeakProgressWitness({ depth: 0, action_index: 0, trace: [], states: _, missed_event: Inc(ev) })) => ev.value() == 1
		_ => Bool.False
	}
	weak_k_base = match Model.prove_k_inductive(weak_m, { max_k: 2 }) {
		Ok(WeakProgressWitness({ k: 1, phase: Base(0), action_index: 0, trace: [], states: _, missed_event: Inc(ev) })) => ev.value() == 1
		_ => Bool.False
	}

	# Step-phase WeakProgressWitness in k-induction when `s <= 1` has valid witness `1`,
	# so Base(0) and Base(1) pass, while unreachable `s >= 2` uses weak witness `0`
	# even though `d = 2` is enabled!
	step_weak_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => Solve.if_else_claim(s.lte(1), d.eq(1), d.eq(2))
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|s| Inc(Solve.if_else(s.lte(1), Solve.Uint.from_u8(1), Solve.Uint.from_u8(0)))),
	})
	step_weak_m = tiny_machine([step_weak_inc], [Model.at_rest("never rests", |s| s.eq(99))])
	weak_k_step = match Model.prove_k_inductive(step_weak_m, { max_k: 2 }) {
		Ok(WeakProgressWitness({ k: 2, phase: Step, action_index: 0, trace: _, states: _, missed_event: Inc(ev) })) => ev.value() == 2
		_ => Bool.False
	}

	stalled_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => d.eq(1).both(s.eq(99))
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	stalled_m = tiny_machine([stalled_inc], [Model.at_rest("never stops", |_| Solve.truth(Bool.False))])
	deadlock_ok = match Model.bmc(stalled_m, { depth: 1 }) {
		Ok(Deadlock({ depth: 0, rule: "never stops", trace: [], states })) => states.len() == 1
		_ => Bool.False
	}
	strong_ok and weak_ind and weak_bmc and weak_k_base and weak_k_step and deadlock_ok
}

## Empty actions, boundary rejections, budget exhaustion, crash origins, and suite targets.
expect {
	empty_ok = tiny_machine([], [Model.always("init zero", |s| s.eq(0)), Model.at_rest("rest at zero", |s| s.eq(0)), Model.sometimes("zero", |s| s.eq(0))])
	ind_empty = match Model.prove_inductive(empty_ok, {}) {
		Ok(Vacuous({ reason: NoStep, effort: _ })) => Bool.True
		_ => Bool.False
	}
	bmc_empty = match Model.bmc(empty_ok, { depth: 3 }) {
		Ok(Vacuous({ reason: NoStep, effort: _ })) => Bool.True
		_ => Bool.False
	}
	k_empty = match Model.prove_k_inductive(empty_ok, { max_k: 3 }) {
		Ok(Vacuous({ reason: NoStep, effort: _ })) => Bool.True
		_ => Bool.False
	}
	goal_empty = match Model.find_goal(empty_ok, "zero", { depth: 3 }) {
		Ok(Reached({ depth: 0, trace: [], states })) => states.len() == 1
		_ => Bool.False
	}
	empty_dead = tiny_machine([], [Model.at_rest("forbid zero", |s| s.neq(0))])
	dead_zero = Model.prove_inductive(empty_dead, {}) == Ok(BaseDeadlock({ rule: "forbid zero", state: Solve.Uint.from_u8(0) }))
		and Model.bmc(empty_dead, { depth: 2 }) == Ok(Deadlock({ depth: 0, rule: "forbid zero", trace: [], states: [Solve.Uint.from_u8(0)] }))

	max_k_zero = Model.prove_k_inductive(tiny_machine([], []), { max_k: 0 }) == Err(Malformed)
	noop = Model.symbolic_action(Reset, |_| Solve.truth(Bool.True), |s| s)
	too_many = Model.prove_inductive(tiny_machine(List.repeat(noop, 257), []), {}) == Err(TooManyActions(257))

	mul_machine = {
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		init: { a: Solve.Uint.of_width(0, 10), b: Solve.Uint.of_width(0, 10) },
		same: |x, y| x.a.eq(y.a).both(x.b.eq(y.b)),
		choose: |c, x, y| { a: Solve.if_else(c, x.a, y.a), b: Solve.if_else(c, x.b, y.b) },
		share: |x| { a: x.a.shared(), b: x.b.shared() },
		actions: [Model.symbolic_action(Reset, |_| Solve.truth(Bool.True), |s| s)],
		rules: [
			Model.step_always("mul commutes", |{ before, event: _, after }| after.a.times_wrap(after.b).eq(before.b.times_wrap(before.a))),
		],
	}
	step_gave_up = match Model.prove_inductive(mul_machine, { budget: 5 }) {
		Ok(GaveUp({ phase: Step(0), effort: _ })) => Bool.True
		_ => Bool.False
	}

	hard_confirm = {
		vars: Solve.u8,
		init: Solve.Uint.from_u8(0),
		same: |a, b| a.eq(b),
		choose: |c, a, b| Solve.if_else(c, a, b),
		share: |s| s.shared(),
		actions: [
			Model.symbolic_action_with({
				event: Solve.map2(Solve.uint(10), Solve.uint(10), |a, b| Pair(a, b)),
				guard: |_, ev| match ev {
					Pair(a, b) => a.times_wrap(b).neq(b.times_wrap(a))
					Noop => Solve.truth(Bool.False)
				},
				step: |s, _| s.plus_wrap(1),
				progress_witness: Witness(|_| Pair(Solve.Uint.of_width(0, 10), Solve.Uint.of_width(0, 10))),
			}),
		],
		rules: [Model.at_rest("never rests", |_| Solve.truth(Bool.False))],
	}
	confirm_gave_up = match Model.prove_inductive(hard_confirm, { budget: 5 }) {
		Ok(GaveUp({ phase: ConfirmWitness(0), effort: _ })) => Bool.True
		_ => Bool.False
	}
	bmc_confirm_gave_up = match Model.bmc(hard_confirm, { depth: 1, budget: 5 }) {
		Ok(GaveUp({ depth: 0, phase: ConfirmWitness(0), effort: _ })) => Bool.True
		_ => Bool.False
	}
	k_confirm_gave_up = match Model.prove_k_inductive(hard_confirm, { max_k: 2, budget: 5 }) {
		Ok(GaveUp({ k: 1, phase: ConfirmWitness(0), effort: _ })) => Bool.True
		_ => Bool.False
	}

	base_violated = Model.prove_inductive(tiny_machine([], [Model.always("nonzero", |s| s.neq(0))]), {})
		== Ok(BaseViolated({ rule: "nonzero", state: Solve.Uint.from_u8(0) }))
	base_crashes = Model.prove_inductive(tiny_machine([], [Model.always("underflow", |s| (s - 1).gte(0))]), {})
		== Ok(BaseCrashes({ rule: "underflow", state: Solve.Uint.from_u8(0) }))
	step_crashes = match Model.prove_inductive(
		tiny_machine([Model.symbolic_action(Reset, |_| Solve.truth(Bool.True), |s| s + 1)], [Model.always("nonneg", |s| s.gte(0))]),
		{},
	) {
		Ok(StepCrashes({ origin: Step, state, event: Reset })) => state.value() == 255
		_ => Bool.False
	}
	post_rule_crashes = match Model.prove_inductive(
		tiny_machine(
			[Model.symbolic_action(Reset, |s| s.eq(1), |s| s - 1)],
			[Model.always("ok", |s| s.lte(1)), Model.step_always("post_sub", |{ before: _, event: _, after }| (after - 1).gte(0))],
		),
		{},
	) {
		Ok(StepCrashes({ origin: Rule("post_sub"), state, event: Reset })) => state.value() == 1
		_ => Bool.False
	}

	w64 = mk_window_spec(Solve.u64, Solve.Uint.from_u64(0), U64.highest, 16, 64)
	t_ind = Model.prove_inductive_target({
		name: "window_inductive",
		machine: mk_window(w64, w64.safe_send, w64.strong_rules),
		show_state: |_| "s",
		show_event: |_| "e",
		paired_target_name: "window",
	})
	t_bmc = Model.bmc_target({
		name: "window_bmc",
		machine: mk_window(w64, w64.off_by_one_send, w64.strong_rules),
		depth: 6,
		show_state: |_| "s",
		show_event: |_| "e",
		paired_target_name: "window",
	})
	t_k = Model.prove_k_inductive_target({
		name: "pipe_k",
		machine: pipe_machine(pipe_limit),
		max_k: 4,
		show_state: |_| "s",
		show_event: |_| "e",
		paired_target_name: "pipe",
	})
	sorted = Model.sort_rules(w64.strong_rules)
	targets_ok = Target.count(t_ind) == 1
		and Target.kind(t_ind) == ModelExplore
		and Target.name(t_ind) == "window_inductive"
		and Target.paired_target(t_ind) == "window"
		and Target.kind(t_bmc) == ModelExplore
		and Target.paired_target(t_bmc) == "window"
		and Target.kind(t_k) == ModelExplore
		and Target.paired_target(t_k) == "pipe"
		and sorted.always.len() == 4
		and sorted.step_always.len() == 2
		and sorted.goals.len() == 1
		and sorted.step_goals.len() == 1

	ind_empty
		and bmc_empty
		and k_empty
		and goal_empty
		and dead_zero
		and max_k_zero
		and too_many
		and step_gave_up
		and confirm_gave_up
		and bmc_confirm_gave_up
		and k_confirm_gave_up
		and base_violated
		and base_crashes
		and step_crashes
		and post_rule_crashes
		and targets_ok
}

# ===========================================================================
# Wave 2A: Auto-LRAT Certification, Action-Guard Non-Vacuity, Goal Checking,
# and Zero-SAT Differential `cross_check`
# ===========================================================================

CounterEvent : [Tick, Clear]

counter_sym_machine : List(Model.Rule(Solve.Uint, CounterEvent, Solve.Claim)) -> Model.SymbolicMachine(Solve.Uint, CounterEvent)
counter_sym_machine = |rules| {
	vars: Solve.u8,
	init: Solve.Uint.from_u8(0),
	same: |a, b| a.eq(b),
	choose: |c, a, b| Solve.if_else(c, a, b),
	share: |s| s.shared(),
	actions: [
		Model.symbolic_action(Tick, |s| s.lt(3), |s| s + 1),
		Model.symbolic_action(Clear, |s| s.eq(3), |_| Solve.Uint.from_u8(0)),
	],
	rules,
}

counter_conc_machine : List(Model.Rule(U8, CounterEvent, Bool)) -> Model.Machine(U8, CounterEvent)
counter_conc_machine = |rules| {
	init: 0,
	enabled: |s| {
		var $evs = []
		if s < 3 {
			$evs = $evs.append(Tick)
		}
		if s == 3 {
			$evs = $evs.append(Clear)
		}
		$evs
	},
	step: |s, ev| match ev {
		Tick => s + 1
		Clear => 0
	},
	rules,
}

has_proof_steps : Try(U64, [NotCertified]) -> Bool
has_proof_steps = |steps| match steps {
	Ok(_) => Bool.True
	Err(NotCertified) => Bool.False
}

## Auto-LRAT certification across `prove_inductive_detailed`, `bmc_detailed`,
## `prove_k_inductive_detailed` (certifying only the winning UNSAT `k*`), and
## `find_goal_detailed` under `Off`, `Auto`, and `Always`.
expect {
	counter_with_rest = counter_sym_machine([
		Model.always("le 3", |s| s.lte(3)),
		Model.at_rest("never stops", |_| Solve.truth(Bool.False)),
		Model.sometimes("unreachable", |s| s.eq(9)),
	])
	ind_off = Model.prove_inductive_detailed(counter_with_rest, { budget: 100_000, certify: Off })?
	ind_auto = Model.prove_inductive_detailed(counter_with_rest, { budget: 100_000, certify: Auto })?
	ind_always = Model.prove_inductive_detailed(counter_with_rest, { budget: 100_000, certify: Always })?

	off_proved_claims = ind_off.claims.keep_if(|c| c.query_kind == "symbolic_inductive")
	auto_proved_claims = ind_auto.claims.keep_if(|c| c.query_kind == "symbolic_inductive")
	always_proved_claims = ind_always.claims.keep_if(|c| c.query_kind == "symbolic_inductive")

	pipe8 : Model.SymbolicMachine(PipeState, PipeEvent)
	pipe8 = {
		vars: { stage1: Solve.u8, stage2: Solve.u8 }.Solve,
		init: { stage1: Solve.Uint.from_u8(0), stage2: Solve.Uint.from_u8(0) },
		same: |a, b| a.stage1.eq(b.stage1).both(a.stage2.eq(b.stage2)),
		choose: |c, a, b| { stage1: Solve.if_else(c, a.stage1, b.stage1), stage2: Solve.if_else(c, a.stage2, b.stage2) },
		share: |s| { stage1: s.stage1.shared(), stage2: s.stage2.shared() },
		actions: [
			Model.symbolic_action_with({
				event: Solve.map(Solve.u8, |v| Load(v)),
				guard: |_, ev| match ev {
					Load(v) => v.lte(10)
					Shift => Solve.truth(Bool.False)
				},
				step: |s, ev| match ev {
					Load(v) => { stage1: v, stage2: s.stage2 }
					Shift => s
				},
			}),
			Model.symbolic_action(
				Shift,
				|_| Solve.truth(Bool.True),
				|s| { stage1: Solve.Uint.from_u8(0), stage2: s.stage1 },
			),
		],
		rules: [Model.always("output stays within limit", |s| s.stage2.lte(10))],
	}
	k_auto = Model.prove_k_inductive_detailed(pipe8, { max_k: 4, budget: 100_000, certify: Auto })?
	k_always = Model.prove_k_inductive_detailed(pipe8, { max_k: 4, budget: 100_000, certify: Always })?
	k_off = Model.prove_k_inductive_detailed(pipe8, { max_k: 4, budget: 100_000, certify: Off })?
	k_step1 = k_auto.claims.find_first(|c| c.name == "k_inductive_step_1")?
	k_base1 = k_auto.claims.find_first(|c| c.name == "bmc_step_1")?
	k_step2 = k_auto.claims.find_first(|c| c.name == "k_inductive_step_2")?
	k_always_step2 = k_always.claims.find_first(|c| c.name == "k_inductive_step_2")?
	k_off_step2 = k_off.claims.find_first(|c| c.name == "k_inductive_step_2")?

	bmc_auto = Model.bmc_detailed(counter_with_rest, { depth: 2, budget: 100_000, certify: Auto })?
	bmc_off = Model.bmc_detailed(counter_with_rest, { depth: 2, budget: 100_000, certify: Off })?
	bmc_auto_proofs = bmc_auto.claims.keep_if(|c| c.query_kind == "symbolic_bmc")
	bmc_off_proofs = bmc_off.claims.keep_if(|c| c.query_kind == "symbolic_bmc")
	goal_auto = Model.find_goal_detailed(counter_with_rest, "unreachable", { depth: 2, budget: 100_000, certify: Auto })?
	goal_always = Model.find_goal_detailed(counter_with_rest, "unreachable", { depth: 2, budget: 100_000, certify: Always })?
	goal_off = Model.find_goal_detailed(counter_with_rest, "unreachable", { depth: 2, budget: 100_000, certify: Off })?

	actual =
		\\ind_off_certified: ${Str.inspect(off_proved_claims.any(|c| c.certified or c.certify_requested))}
		\\ind_auto_all_certified: ${Str.inspect(auto_proved_claims.len() == 3 and auto_proved_claims.all(|c| c.certified and c.certify_requested and has_proof_steps(c.proof_steps)))}
		\\ind_always_all_certified: ${Str.inspect(always_proved_claims.len() == 3 and always_proved_claims.all(|c| c.certified and c.certify_requested and has_proof_steps(c.proof_steps)))}
		\\k_step1: ${k_step1.verdict}/${Str.inspect(k_step1.certified)}/${Str.inspect(k_step1.certify_requested)}
		\\k_base1: ${k_base1.verdict}/${Str.inspect(k_base1.certified)}
		\\k_step2: ${k_step2.verdict}/${Str.inspect(k_step2.certified)}/${Str.inspect(k_step2.certify_requested)}/${Str.inspect(has_proof_steps(k_step2.proof_steps))}
		\\k_always_step2: ${k_always_step2.verdict}/${Str.inspect(k_always_step2.certified)}/${Str.inspect(k_always_step2.certify_requested)}
		\\k_off_step2: ${k_off_step2.verdict}/${Str.inspect(k_off_step2.certified)}/${Str.inspect(k_off_step2.certify_requested)}
		\\bmc_auto: ${Str.inspect(bmc_auto_proofs.len() == 4 and bmc_auto_proofs.all(|c| c.certified and has_proof_steps(c.proof_steps)))}
		\\bmc_off: ${Str.inspect(bmc_off_proofs.len() == 4 and bmc_off_proofs.all(|c| !c.certified and !c.certify_requested))}
		\\goal_auto: ${Str.inspect(goal_auto.verdict == Unreached({ depth: 2 }) and goal_auto.claims.all(|c| c.certified and c.certify_requested))}
		\\goal_always: ${Str.inspect(goal_always.verdict == Unreached({ depth: 2 }) and goal_always.claims.all(|c| c.certified and c.certify_requested))}
		\\goal_off: ${Str.inspect(goal_off.verdict == Unreached({ depth: 2 }) and goal_off.claims.all(|c| !c.certified and !c.certify_requested))}

	expected =
		\\ind_off_certified: False
		\\ind_auto_all_certified: True
		\\ind_always_all_certified: True
		\\k_step1: Refuted/False/False
		\\k_base1: Proved/True
		\\k_step2: Proved/True/True/True
		\\k_always_step2: Proved/True/True
		\\k_off_step2: Proved/False/False
		\\bmc_auto: True
		\\bmc_off: True
		\\goal_auto: True
		\\goal_always: True
		\\goal_off: True

	actual == expected
}

## Action-guard non-vacuity catches unsatisfiable guards (`VacuousAction`), respects
## `vacuity: Ignore`, and never false-positives on deadlock-free `at_rest(_, |_| False)`
## or finite-diameter simple-path `k`-induction proofs whose length-`k` prefix is UNSAT.
expect {
	dead_action_machine = tiny_machine(
		[
			Model.symbolic_action(Reset, |s| s.lte(5), |_| Solve.Uint.from_u8(0)),
			Model.symbolic_action_with({
				event: Solve.map(Solve.u8, |d| Inc(d)),
				guard: |s, _| s.gt(10),
				step: |s, _| s,
			}),
		],
		[Model.always("bounded", |s| s.lte(5))],
	)

	ind_vac = Model.prove_inductive_detailed(dead_action_machine, {})?
	ind_ign = Model.prove_inductive_detailed(dead_action_machine, { vacuity: Ignore })?
	k_vac = Model.prove_k_inductive_detailed(dead_action_machine, { max_k: 2 })?
	k_ign = Model.prove_k_inductive_detailed(dead_action_machine, { max_k: 2, vacuity: Ignore })?

	ind_vac_idx = match ind_vac.verdict {
		VacuousAction({ action_index, effort: _ }) => action_index.to_str()
		_ => "other"
	}
	k_vac_idx = match k_vac.verdict {
		VacuousAction({ action_index, effort: _ }) => action_index.to_str()
		_ => "other"
	}
	vac_claim0 = ind_vac.claims.find_first(|c| c.name == "guard_vacuity_action_0")?
	vac_claim1 = ind_vac.claims.find_first(|c| c.name == "guard_vacuity_action_1")?
	ign_claim0 = ind_ign.claims.find_first(|c| c.name == "inductive_action_0")?
	k_ign_step = k_ign.claims.find_first(|c| c.name == "k_inductive_step_1")?

	# Deadlock-free `at_rest(_, |_| False)` has an UNSAT premise by design and must pass.
	rest_counter = counter_sym_machine([
		Model.always("le 3", |s| s.lte(3)),
		Model.at_rest("never stops", |_| Solve.truth(Bool.False)),
	])
	ring_res = Model.prove_inductive_detailed(rest_counter, { budget: 100_000, vacuity: Check })?
	ring_rest_claim = ring_res.claims.find_first(|c| c.name == "inductive_at_rest")?
	ring_proved = match ring_res.verdict {
		Proved({ actions_checked: 2, .. }) => Bool.True
		_ => Bool.False
	}

	# Finite-diameter machine: `0 <-> 1` cycle plus unreachable chain `2 -> 3 -> 4`.
	# Under `always("safe", s <= 3)`, `k = 1` fails (`3 -> 4`), `k = 2` fails (`2 -> 3 -> 4`),
	# and `k = 3` proves purely because simple-path distinctness makes all length-3 paths UNSAT;
	# every action guard is satisfiable under `s <= 3`, so `vacuity: Check` must NOT false-positive.
	finite_diam_machine : Model.SymbolicMachine(Solve.Uint, [Cycle, Step2, Step3])
	finite_diam_machine = {
		vars: Solve.u8,
		init: Solve.Uint.from_u8(0),
		same: |a, b| a.eq(b),
		choose: |c, a, b| Solve.if_else(c, a, b),
		share: |s| s.shared(),
		actions: [
			Model.symbolic_action(Cycle, |s| s.lte(1), |s| Solve.if_else(s.eq(0), Solve.Uint.from_u8(1), Solve.Uint.from_u8(0))),
			Model.symbolic_action(Step2, |s| s.eq(2), |_| Solve.Uint.from_u8(3)),
			Model.symbolic_action(Step3, |s| s.eq(3), |_| Solve.Uint.from_u8(4)),
		],
		rules: [Model.always("safe", |s| s.lte(3))],
	}
	fd_res = Model.prove_k_inductive_detailed(finite_diam_machine, { max_k: 4, vacuity: Check })?
	fd_proved_k = match fd_res.verdict {
		Proved({ k, .. }) => k.to_str()
		_ => "other"
	}

	actual =
		\\ind_vac_idx: ${ind_vac_idx}
		\\ind_vac_entries: ${Str.inspect(ind_vac.action_vacuity.map(|e| (e.action_index, e.status)))}
		\\vac_claim0: ${vac_claim0.verdict}/${vac_claim0.vacuity_status}/${Str.inspect(vac_claim0.vacuous)}
		\\vac_claim1: ${vac_claim1.verdict}/${vac_claim1.vacuity_status}/${Str.inspect(vac_claim1.vacuous)}
		\\ind_ign_vac_status: ${ign_claim0.vacuity_status}/${Str.inspect(ind_ign.action_vacuity.is_empty())}
		\\k_vac_idx: ${k_vac_idx}
		\\k_ign_vac_status: ${k_ign_step.vacuity_status}
		\\ring_at_rest_ok: ${Str.inspect(ring_proved)}/${ring_rest_claim.vacuity_status}/${Str.inspect(ring_rest_claim.vacuous)}
		\\finite_diam_k: ${fd_proved_k}/${Str.inspect(fd_res.action_vacuity.all(|e| e.status == Satisfiable))}

	expected =
		\\ind_vac_idx: 1
		\\ind_vac_entries: [(0, Satisfiable), (1, Vacuous)]
		\\vac_claim0: Found/checked_witnessed/False
		\\vac_claim1: Vacuous/vacuous/True
		\\ind_ign_vac_status: ignored/True
		\\k_vac_idx: 1
		\\k_ign_vac_status: ignored
		\\ring_at_rest_ok: True/not_applicable/False
		\\finite_diam_k: 3/True

	actual == expected
}

## `check_goals: CheckWithin(d)` synthesizes witnesses for reached `sometimes` and
## `step_sometimes` goals, reports `Unreached` for unreachable goals, and leaves
## `goals` empty under `Ignore` across `prove_inductive`, `bmc`, and `prove_k_inductive`.
expect {
	reachable_counter = counter_sym_machine([
		Model.always("le 3", |s| s.lte(3)),
		Model.sometimes("reaches 3", |s| s.eq(3)),
		Model.step_sometimes("clears 3 to 0", |{ before, event, after }| Solve.all([Solve.truth(event == Clear), before.eq(3), after.eq(0)])),
	])
	mixed_counter = counter_sym_machine([
		Model.always("le 3", |s| s.lte(3)),
		Model.sometimes("reaches 2", |s| s.eq(2)),
		Model.sometimes("reaches 99", |s| s.eq(99)),
	])

	ind_ignore = Model.prove_inductive_detailed(reachable_counter, { check_goals: Ignore })?
	ind_checked = Model.prove_inductive_detailed(reachable_counter, { check_goals: CheckWithin(5) })?
	bmc_checked = Model.bmc_detailed(mixed_counter, { depth: 2, check_goals: CheckWithin(3) })?
	k_checked = Model.prove_k_inductive_detailed(reachable_counter, { max_k: 2, check_goals: CheckWithin(5) })?

	summarize_goals = |goals|
		goals.map(
			|g| match g.verdict {
				Reached({ depth, trace, states: _ }) => "${g.name}:Reached(${depth.to_str()},${trace.len().to_str()})"
				Unreached({ depth }) => "${g.name}:Unreached(${depth.to_str()})"
				NoSuchGoal => "${g.name}:NoSuchGoal"
				GaveUp({ depth, effort: _ }) => "${g.name}:GaveUp(${depth.to_str()})"
			},
		)

	# Verify suite targets accept `certify`, `vacuity`, and `check_goals` options.
	t_ind = Model.prove_inductive_target({
		name: "counter_ind",
		machine: reachable_counter,
		show_state: |s| s.value().to_str(),
		show_event: Str.inspect,
		certify: Always,
		vacuity: Check,
		check_goals: CheckWithin(5),
	})
	t_bmc = Model.bmc_target({
		name: "counter_bmc",
		machine: mixed_counter,
		depth: 3,
		show_state: |s| s.value().to_str(),
		show_event: Str.inspect,
		certify: Auto,
		check_goals: CheckWithin(3),
	})
	t_k = Model.prove_k_inductive_target({
		name: "counter_k",
		machine: reachable_counter,
		max_k: 2,
		show_state: |s| s.value().to_str(),
		show_event: Str.inspect,
		certify: Always,
		vacuity: Check,
		check_goals: CheckWithin(5),
	})

	actual =
		\\ind_ignore: ${Str.inspect(ind_ignore.goals.len())}
		\\ind_checked: ${Str.inspect(summarize_goals(ind_checked.goals))}
		\\ind_has_goal_claims: ${Str.inspect(ind_checked.claims.any(|c| c.query_kind == "symbolic_find_goal"))}
		\\bmc_checked: ${Str.inspect(summarize_goals(bmc_checked.goals))}
		\\k_checked: ${Str.inspect(summarize_goals(k_checked.goals))}
		\\targets: ${Str.inspect((Target.kind(t_ind), Target.kind(t_bmc), Target.kind(t_k)))}

	expected =
		\\ind_ignore: 0
		\\ind_checked: ["reaches 3:Reached(3,3)", "clears 3 to 0:Reached(4,4)"]
		\\ind_has_goal_claims: True
		\\bmc_checked: ["reaches 2:Reached(2,2)", "reaches 99:Unreached(3)"]
		\\k_checked: ["reaches 3:Reached(3,3)", "clears 3 to 0:Reached(4,4)"]
		\\targets: (ModelExplore, ModelExplore, ModelExplore)

	actual == expected
}

## Zero-SAT differential `cross_check` agrees on matching concrete and symbolic
## models across `unit_bridge`, `cross_check_trace`, `cross_check_explore`
## (bounded, exhausted, and `max_states`-capped), `replay_symbolic_trace`,
## parameterized bridges, and fuzz target constructors.
expect {
	sym_rules = [
		Model.always("le 3", |s| s.lte(3)),
		Model.step_always(
			"step shape",
			|{ before, event, after }| match event {
				Tick => after.eq(before + 1)
				Clear => before.eq(3).both(after.eq(0))
			},
		),
		Model.at_rest("never stops", |_| Solve.truth(Bool.False)),
		Model.sometimes("reaches 3", |s| s.eq(3)),
		Model.step_sometimes("clears", |{ before: _, event, after: _ }| Solve.truth(event == Clear)),
	]
	conc_rules = [
		Model.always("le 3", |s| s <= 3),
		Model.step_always(
			"step shape",
			|{ before, event, after }| match event {
				Tick => after == before + 1
				Clear => before == 3 and after == 0
			},
		),
		Model.at_rest("never stops", |_| Bool.False),
		Model.sometimes("reaches 3", |s| s == 3),
		Model.step_sometimes("clears", |{ before: _, event, after: _ }| event == Clear),
	]
	sym_m = counter_sym_machine(sym_rules)
	conc_m = counter_conc_machine(conc_rules)
	bridge = Model.unit_bridge(sym_m, Solve.Uint.from_u8)

	trace_ok = Model.cross_check_trace({
		concrete: conc_m,
		symbolic: sym_m,
		bridge,
		trace: [Tick, Tick, Tick, Clear, Tick],
	})
	disabled_ok = Model.cross_check_trace({
		concrete: conc_m,
		symbolic: sym_m,
		bridge,
		trace: [Tick, Clear],
	})
	explore_bounded = Model.cross_check_explore({
		concrete: conc_m,
		symbolic: sym_m,
		bridge,
		depth: 2,
		key: |s| s,
	})
	explore_exhausted = Model.cross_check_explore({
		concrete: conc_m,
		symbolic: sym_m,
		bridge,
		depth: 5,
		key: |s| s,
	})
	explore_capped = Model.cross_check_explore({
		concrete: conc_m,
		symbolic: sym_m,
		bridge,
		depth: 5,
		key: |s| s,
		max_states: 2,
	})

	# Replay a synthesized symbolic goal witness trace on the concrete machine.
	goal_trace = match Model.find_goal(sym_m, "clears", { depth: 5 })? {
		Reached({ depth: _, trace, states: _ }) => trace
		_ => []
	}
	replayed = Model.replay_symbolic_trace({
		concrete: conc_m,
		symbolic: sym_m,
		bridge,
		lower_event: |ev| ev,
		trace: goal_trace,
	})

	# Parameterized bridge on the 2-stage pipeline (`Load(v)` / `Shift`).
	pipe_conc : Model.Machine({ stage1 : U64, stage2 : U64 }, [Load(U64), Shift])
	pipe_conc = {
		init: { stage1: 0, stage2: 0 },
		enabled: |_| [Load(42), Load(pipe_limit), Shift],
		step: |s, ev| match ev {
			Load(v) => { stage1: v, stage2: s.stage2 }
			Shift => { stage1: 0, stage2: s.stage1 }
		},
		rules: [Model.always("output stays within limit", |s| s.stage2 <= pipe_limit)],
	}
	pipe_sym = pipe_machine(pipe_limit)
	pipe_bridge : Model.CrossCheckBridge({ stage1 : U64, stage2 : U64 }, [Load(U64), Shift], PipeState, PipeEvent)
	pipe_bridge = {
		lift_state: |s| { stage1: Solve.Uint.from_u64(s.stage1), stage2: Solve.Uint.from_u64(s.stage2) },
		lift_event: |ev| match ev {
			Load(v) => Load(Solve.Uint.from_u64(v))
			Shift => Shift
		},
		action_index: |ev| match ev {
			Load(_) => 0
			Shift => 1
		},
		probe_events: |_| [Load(pipe_limit + 1), Shift],
	}
	pipe_checked = Model.cross_check_explore({
		concrete: pipe_conc,
		symbolic: pipe_sym,
		bridge: pipe_bridge,
		depth: 4,
		key: |s| (s.stage1, s.stage2),
	})

	t_walk = Model.cross_check_walk_target({
		name: "counter_cross_walk",
		concrete: conc_m,
		symbolic: sym_m,
		bridge,
		paired_target_name: "counter_ind",
	})
	t_apply = Model.cross_check_apply_target({
		name: "counter_cross_apply",
		concrete: conc_m,
		symbolic: sym_m,
		bridge,
		decode: |bytes| bytes.map(|b| if (b % 2 == 0) Tick else Clear),
		paired_target_name: "counter_ind",
	})

	actual =
		\\trace_ok: ${Str.inspect(trace_ok)}
		\\disabled_ok: ${Str.inspect(disabled_ok)}
		\\explore_bounded: ${Str.inspect(explore_bounded)}
		\\explore_exhausted: ${Str.inspect(explore_exhausted)}
		\\explore_capped: ${Str.inspect(explore_capped)}
		\\replayed: ${Str.inspect(replayed)}
		\\pipe_checked: ${Str.inspect(pipe_checked)}
		\\targets: ${Str.inspect((Target.kind(t_walk), Target.paired_target(t_walk), Target.kind(t_apply), Target.paired_target(t_apply)))}

	expected =
		\\trace_ok: Agreed({ extent: Trace, states: 6, steps: 5 })
		\\disabled_ok: Disabled({ at: 1, trace: [Tick] })
		\\explore_bounded: Agreed({ extent: Bounded, states: 3, steps: 2 })
		\\explore_exhausted: Agreed({ extent: Exhausted, states: 4, steps: 4 })
		\\explore_capped: Agreed({ extent: Bounded, states: 2, steps: 2 })
		\\replayed: Agreed({ extent: Trace, states: 5, steps: 4 })
		\\pipe_checked: Agreed({ extent: Probed, states: 9, steps: 27 })
		\\targets: (Property, "counter_ind", Property, "counter_ind")

	actual == expected
}

## Zero-SAT `cross_check` catches intentional discrepancies across `init`, `guard`
## (both under-permissive and over-permissive), `step`, `same`/`share`/`choose`,
## `at_rest`, matched rules (`always`, `step_always`, `sometimes`, `step_sometimes`,
## `at_rest`), symbolic-only auxiliary invariants, rule inventory, invalid action
## index, and symbolic overflow crashes.
expect {
	base_sym = counter_sym_machine([
		Model.always("le 3", |s| s.lte(3)),
		Model.step_always("step inc", |{ before, event, after }| if (event == Tick) after.eq(before + 1) else after.eq(0)),
		Model.at_rest("never stops", |_| Solve.truth(Bool.False)),
		Model.sometimes("reaches 2", |s| s.eq(2)),
		Model.step_sometimes("clears", |{ before: _, event, after: _ }| Solve.truth(event == Clear)),
	])
	base_conc = counter_conc_machine([
		Model.always("le 3", |s| s <= 3),
		Model.step_always("step inc", |{ before, event, after }| if (event == Tick) after == before + 1 else after == 0),
		Model.at_rest("never stops", |_| Bool.False),
		Model.sometimes("reaches 2", |s| s == 2),
		Model.step_sometimes("clears", |{ before: _, event, after: _ }| event == Clear),
	])
	base_bridge = Model.unit_bridge(base_sym, Solve.Uint.from_u8)

	# 1. Init mismatch.
	bad_init = Model.cross_check_explore({
		concrete: base_conc,
		symbolic: { ..base_sym, init: Solve.Uint.from_u8(1) },
		bridge: base_bridge,
		depth: 2,
		key: |s| s,
	})

	# 2. Guard mismatch (under-permissive symbolic guard: concrete enables Tick at s = 2, symbolic stops at s < 2).
	under_guard_sym = {
		..base_sym,
		actions: [
			Model.symbolic_action(Tick, |s| s.lt(2), |s| s + 1),
			Model.symbolic_action(Clear, |s| s.eq(3), |_| Solve.Uint.from_u8(0)),
		],
	}
	bad_guard_under = Model.cross_check_explore({
		concrete: base_conc,
		symbolic: under_guard_sym,
		bridge: Model.unit_bridge(under_guard_sym, Solve.Uint.from_u8),
		depth: 4,
		key: |s| s,
	})

	# 3. Guard mismatch (over-permissive symbolic guard: symbolic enables Clear at s = 0 while concrete disables it).
	over_guard_sym = {
		..base_sym,
		actions: [
			Model.symbolic_action(Tick, |s| s.lt(3), |s| s + 1),
			Model.symbolic_action(Clear, |_| Solve.truth(Bool.True), |_| Solve.Uint.from_u8(0)),
		],
	}
	bad_guard_over = Model.cross_check_explore({
		concrete: base_conc,
		symbolic: over_guard_sym,
		bridge: Model.unit_bridge(over_guard_sym, Solve.Uint.from_u8),
		depth: 2,
		key: |s| s,
	})

	# 4. Step mismatch (symbolic Tick adds 2 instead of 1).
	bad_step_sym = {
		..base_sym,
		actions: [
			Model.symbolic_action(Tick, |s| s.lt(3), |s| s + 2),
			Model.symbolic_action(Clear, |s| s.eq(3), |_| Solve.Uint.from_u8(0)),
		],
	}
	bad_step = Model.cross_check_explore({
		concrete: base_conc,
		symbolic: bad_step_sym,
		bridge: Model.unit_bridge(bad_step_sym, Solve.Uint.from_u8),
		depth: 2,
		key: |s| s,
	})

	# 5. Helper mismatches: `same` always True, `choose` always picks first branch, `share` mutates value.
	no_rest_conc = counter_conc_machine([Model.always("le 3", |s| s <= 3)])
	no_rest_sym = counter_sym_machine([Model.always("le 3", |s| s.lte(3))])
	bad_same = Model.cross_check_trace({
		concrete: no_rest_conc,
		symbolic: { ..no_rest_sym, same: |_, _| Solve.truth(Bool.True) },
		bridge: base_bridge,
		trace: [Tick],
	})
	bad_choose = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: { ..base_sym, choose: |_, a, _| a },
		bridge: base_bridge,
		trace: [Tick],
	})
	bad_share = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: { ..base_sym, share: |s| s.plus_wrap(1) },
		bridge: base_bridge,
		trace: [Tick],
	})

	# 6. `at_rest` mismatch: concrete self-loops at s = 3 (`Clear` disabled, wait: concrete stops at s = 3 while symbolic says not at rest via weak witness or vice versa).
	# Here concrete has no enabled events at s = 1 (at rest), while symbolic `Tick` is disabled too,
	# except concrete's `Clear` is a self-loop at s = 0 vs symbolic `Clear` changing state, OR
	# symbolic has a parameterized action with a weak `progress_witness` that self-loops while concrete progresses!
	rest_conc : Model.Machine(U8, [Bump(U8)])
	rest_conc = {
		init: 0,
		enabled: |_| [Bump(1)],
		step: |s, Bump(d)| s + d,
		rules: [Model.at_rest("never rests", |_| Bool.False)],
	}
	rest_sym : Model.SymbolicMachine(Solve.Uint, [Bump(Solve.Uint)])
	rest_sym = {
		vars: Solve.u8,
		init: Solve.Uint.from_u8(0),
		same: |a, b| a.eq(b),
		choose: |c, a, b| Solve.if_else(c, a, b),
		share: |s| s.shared(),
		actions: [
			Model.symbolic_action_with({
				event: Solve.map(Solve.u8, |d| Bump(d)),
				guard: |_, Bump(d)| d.eq(1),
				step: |s, Bump(d)| s.plus_wrap(d),
				# Weak witness picks d = 0 (guard False), so symbolic `at_rest` thinks init is at rest!
				progress_witness: Witness(|_| Bump(Solve.Uint.from_u8(0))),
			}),
		],
		rules: [Model.at_rest("never rests", |_| Solve.truth(Bool.False))],
	}
	rest_bridge : Model.CrossCheckBridge(U8, [Bump(U8)], Solve.Uint, [Bump(Solve.Uint)])
	rest_bridge = {
		lift_state: Solve.Uint.from_u8,
		lift_event: |Bump(d)| Bump(Solve.Uint.from_u8(d)),
		action_index: |_| 0,
	}
	bad_at_rest = Model.cross_check_explore({
		concrete: rest_conc,
		symbolic: rest_sym,
		bridge: rest_bridge,
		depth: 1,
		key: |s| s,
	})

	# 7. Rule mismatches: `always`, `step_always`, `sometimes`, `step_sometimes`, and `at_rest`.
	bad_always_rule = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: { ..base_sym, rules: [Model.always("le 3", |s| s.lte(0))] },
		bridge: base_bridge,
		trace: [Tick],
	})
	bad_step_rule = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: { ..base_sym, rules: [Model.step_always("step inc", |{ before: _, event: _, after }| after.eq(99))] },
		bridge: base_bridge,
		trace: [Tick],
	})
	bad_sometimes_rule = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: { ..base_sym, rules: [Model.sometimes("reaches 2", |s| s.eq(1))] },
		bridge: base_bridge,
		trace: [Tick],
	})
	bad_step_sometimes_rule = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: { ..base_sym, rules: [Model.step_sometimes("clears", |{ before: _, event, after: _ }| Solve.truth(event == Tick))] },
		bridge: base_bridge,
		trace: [Tick],
	})
	stopped_conc : Model.Machine(U8, CounterEvent)
	stopped_conc = { init: 0, enabled: |_| [], step: |s, _| s, rules: [Model.at_rest("zero", |s| s == 0)] }
	stopped_sym = { ..base_sym, actions: [], rules: [Model.at_rest("zero", |s| s.neq(0))] }
	bad_rest_rule = Model.cross_check_trace({
		concrete: stopped_conc,
		symbolic: stopped_sym,
		bridge: Model.unit_bridge(stopped_sym, Solve.Uint.from_u8),
		trace: [],
	})

	# 8. Symbolic-only auxiliary invariant violated vs opted out.
	aux_sym = { ..base_sym, rules: base_sym.rules.append(Model.always("aux lt 2", |s| s.lt(2))) }
	bad_aux = Model.cross_check_explore({
		concrete: base_conc,
		symbolic: aux_sym,
		bridge: base_bridge,
		depth: 4,
		key: |s| s,
	})
	aux_ignored = Model.cross_check_explore({
		concrete: base_conc,
		symbolic: aux_sym,
		bridge: { ..base_bridge, check_symbolic_only_rules: Bool.False },
		depth: 4,
		key: |s| s,
	})

	# 9. Rule inventory mismatch (`require_matching_rules: True`).
	bad_inventory = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: aux_sym,
		bridge: { ..base_bridge, require_matching_rules: Bool.True },
		trace: [],
	})

	# 10. Invalid action index & symbolic crash (`Overflow`).
	bad_action_idx = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: base_sym,
		bridge: { ..base_bridge, action_index: |_| 99 },
		trace: [Tick],
	})
	crash_sym = {
		..base_sym,
		rules: [Model.always("underflow", |s| (s - 1).gte(0))],
	}
	bad_crash = Model.cross_check_trace({
		concrete: base_conc,
		symbolic: crash_sym,
		bridge: base_bridge,
		trace: [],
	})

	actual =
		\\init: ${Str.inspect(bad_init)}
		\\guard_under: ${Str.inspect(bad_guard_under)}
		\\guard_over: ${Str.inspect(bad_guard_over)}
		\\step: ${Str.inspect(bad_step)}
		\\same: ${Str.inspect(bad_same)}
		\\choose: ${Str.inspect(bad_choose)}
		\\share: ${Str.inspect(bad_share)}
		\\at_rest: ${Str.inspect(bad_at_rest)}
		\\rule_always: ${Str.inspect(bad_always_rule)}
		\\rule_step_always: ${Str.inspect(bad_step_rule)}
		\\rule_sometimes: ${Str.inspect(bad_sometimes_rule)}
		\\rule_step_sometimes: ${Str.inspect(bad_step_sometimes_rule)}
		\\rule_at_rest: ${Str.inspect(bad_rest_rule)}
		\\aux_violated: ${Str.inspect(bad_aux)}
		\\aux_ignored: ${Str.inspect(aux_ignored)}
		\\inventory: ${Str.inspect(bad_inventory)}
		\\action_idx: ${Str.inspect(bad_action_idx)}
		\\crash: ${Str.inspect(bad_crash)}

	expected =
		\\init: Disagreed({ discrepancy: InitMismatch({ concrete: 0 }), trace: [] })
		\\guard_under: Disagreed({ discrepancy: GuardMismatch({ concrete_enabled: True, event: Tick, state: 2, symbolic_enabled: False }), trace: [Tick, Tick] })
		\\guard_over: Disagreed({ discrepancy: GuardMismatch({ concrete_enabled: False, event: Clear, state: 0, symbolic_enabled: True }), trace: [] })
		\\step: Disagreed({ discrepancy: StepMismatch({ concrete_after: 1, event: Tick, state: 0 }), trace: [Tick] })
		\\same: Disagreed({ discrepancy: HelperMismatch({ helper: Same, state: 1 }), trace: [Tick] })
		\\choose: Disagreed({ discrepancy: HelperMismatch({ helper: Choose, state: 1 }), trace: [Tick] })
		\\share: Disagreed({ discrepancy: HelperMismatch({ helper: Share, state: 0 }), trace: [] })
		\\at_rest: Disagreed({ discrepancy: AtRestMismatch({ concrete_at_rest: False, state: 0, symbolic_at_rest: True }), trace: [] })
		\\rule_always: Disagreed({ discrepancy: RuleMismatch({ concrete: True, kind: "always", rule: "le 3", state: 1, symbolic: False }), trace: [Tick] })
		\\rule_step_always: Disagreed({ discrepancy: RuleMismatch({ concrete: True, kind: "step_always", rule: "step inc", state: 1, symbolic: False }), trace: [Tick] })
		\\rule_sometimes: Disagreed({ discrepancy: RuleMismatch({ concrete: False, kind: "sometimes", rule: "reaches 2", state: 1, symbolic: True }), trace: [Tick] })
		\\rule_step_sometimes: Disagreed({ discrepancy: RuleMismatch({ concrete: False, kind: "step_sometimes", rule: "clears", state: 1, symbolic: True }), trace: [Tick] })
		\\rule_at_rest: Disagreed({ discrepancy: RuleMismatch({ concrete: True, kind: "at_rest", rule: "zero", state: 0, symbolic: False }), trace: [] })
		\\aux_violated: Disagreed({ discrepancy: SymbolicInvariantViolated({ rule: "aux lt 2", state: 2 }), trace: [Tick, Tick] })
		\\aux_ignored: Agreed({ extent: Exhausted, states: 4, steps: 4 })
		\\inventory: Disagreed({ discrepancy: RuleInventoryMismatch({ kind: "always", rule: "aux lt 2", side: SymbolicOnly }), trace: [] })
		\\action_idx: Disagreed({ discrepancy: InvalidActionIndex({ action_count: 2, event: Tick, index: 99, state: 0 }), trace: [] })
		\\crash: Disagreed({ discrepancy: SymbolicCrashed({ context: "always:underflow", problem: Overflow, state: 0 }), trace: [] })

	actual == expected
}

# ===========================================================================
# M4 Tests: `derive_choose`, `derive_share`, `symbolic_step`
# ===========================================================================

WindowMode : [Idle, Active(Solve.Uint), Pair(Solve.Uint, Solve.Claim)]

RichWindow : { window : { sent : Solve.Uint, acked : Solve.Uint }, mode : WindowMode }

rich_vars : Solve.Vars(RichWindow)
rich_vars = {
	window: { sent: Solve.u16, acked: Solve.u16 }.Solve,
	mode: Solve.map(Solve.u16, |x| Active(x)),
}.Solve

expect {
	active_a : RichWindow
	active_a = { window: { sent: Solve.Uint.from_u16(10), acked: Solve.Uint.from_u16(3) }, mode: Active(Solve.Uint.from_u16(99)) }
	active_b : RichWindow
	active_b = { window: { sent: Solve.Uint.from_u16(20), acked: Solve.Uint.from_u16(5) }, mode: Active(Solve.Uint.from_u16(42)) }
	idle : RichWindow
	idle = { ..active_b, mode: Idle }

	same_tag_ok = match Solve.derive_choose(Solve.truth(Bool.True), active_a, active_b) {
		Ok(picked) => (Solve.domain(rich_vars).equal)(picked, active_a).eval() == Ok(Bool.True)
		Err(_) => Bool.False
	}
	share_ok = match Solve.derive_share(active_a) {
		Ok(shared) => (Solve.domain(rich_vars).equal)(shared, active_a).eval() == Ok(Bool.True)
		Err(_) => Bool.False
	}
	mismatch_ok = match Solve.derive_choose(Solve.truth(Bool.True), idle, active_a) {
		Err(ShapeMismatch("tag mismatch in choose: Idle vs Active")) => Bool.True
		_ => Bool.False
	}
	same_tag_ok and share_ok and mismatch_ok
}

expect {
	is_invalid = |res, needle| match res {
		Err(InvalidRule(msg)) => msg.contains(needle)
		_ => Bool.False
	}
	tag_vars : Solve.Vars([Off, On(Solve.Uint)])
	tag_vars = Solve.map(Solve.u8, |x| On(x))
	list_vars : Solve.Vars({ xs : List(Solve.Uint) })
	list_vars = Solve.map(Solve.map2(Solve.u8, Solve.u8, |a, b| [a, b]), |xs| { xs: xs })
	u8_rec = { a: Solve.u8, b: Solve.u16 }.Solve
	ev_rec = Solve.map(Solve.u8, |delta| { delta: delta })
	ev_single = Solve.u8

	ev_rec_ok = match Model.symbolic_step(u8_rec, ev_rec, "a' = plus_wrap(a, event.delta)\n# comment\nb' = plus_wrap(b, 1)") {
		Ok(step_fn) => {
			next = step_fn({ a: Solve.Uint.from_u8(250), b: Solve.Uint.from_u16(10) }, { delta: Solve.Uint.from_u8(10) })
			next.a.eval() == Ok(4) and next.b.eval() == Ok(11)
		}
		Err(_) => Bool.False
	}
	ev_single_ok = match Model.symbolic_step(u8_rec, ev_single, "a' = plus_wrap(a, event)") {
		Ok(step_fn) => {
			next = step_fn({ a: Solve.Uint.from_u8(5), b: Solve.Uint.from_u16(9) }, Solve.Uint.from_u8(7))
			next.a.eval() == Ok(12) and next.b.eval() == Ok(9)
		}
		Err(_) => Bool.False
	}
	is_invalid(Model.symbolic_step(tag_vars, Solve.pure({}), "a' = 1"), "fixed-shape record states")
		and is_invalid(Model.symbolic_step(list_vars, Solve.pure({}), "xs' = 1"), "fixed-shape record states")
		and is_invalid(Model.symbolic_step(u8_rec, Solve.pure({}), "a = 1"), "must end with")
		and is_invalid(Model.symbolic_step(u8_rec, Solve.pure({}), "a' = 1\na' = 2"), "duplicate assignment")
		and is_invalid(Model.symbolic_step(u8_rec, Solve.pure({}), "nope' = 1"), "unknown state field")
		and is_invalid(Model.symbolic_step(u8_rec, Solve.pure({}), "a' = b"), "width mismatch")
		and is_invalid(Model.symbolic_step(u8_rec, Solve.pure({}), "a' = 300"), "literal 300 does not fit")
		and is_invalid(Model.symbolic_step(u8_rec, Solve.pure({}), "a' = let x = 300 in x"), "literal 300 does not fit")
		and ev_rec_ok
		and ev_single_ok
}

# ---------------------------------------------------------------------------
# A bounded check in which nothing could happen
# ---------------------------------------------------------------------------

## A counter that stops for good at three.
stopping : List(Model.SymbolicAction(Solve.Uint, CounterEvent)) -> Model.SymbolicMachine(Solve.Uint, CounterEvent)
stopping = |extra| {
	..counter_sym_machine([Model.always("at most three", |s| s.lte(3))]),
	actions: [Model.symbolic_action(Tick, |s| s.lt(3), |s| s + 1)].concat(extra),
}

## No state satisfies this guard, so the action is dead.
dead_clear : Model.SymbolicAction(Solve.Uint, CounterEvent)
dead_clear = Model.symbolic_action(Clear, |s| s.lt(2).both(s.gt(5)), |s| s)

bounded_run : Model.SymbolicMachine(Solve.Uint, CounterEvent), Model.BmcOptions -> Str
bounded_run = |machine, options| match Model.bmc(machine, options) {
	Ok(Holds({ depth, longest_run, effort: _ })) => "held to ${depth.to_str()}, ran ${longest_run.to_str()}"
	Ok(Vacuous({ reason: NoStep, effort: _ })) => "vacuous"
	Ok(VacuousAction({ action_index, effort: _ })) => "dead action ${action_index.to_str()}"
	Ok(Violated({ depth, .. })) => "violated at ${depth.to_str()}"
	Ok(GaveUp(_)) => "gave up"
	_ => "other"
}

# The longest run is found on both sides of the bound.
expect [0.U64, 1, 2, 3, 4, 7, 8].map(|steps| bounded_run(stopping([]), { depth: steps })) == [
	"held to 0, ran 0",
	"held to 1, ran 1",
	"held to 2, ran 2",
	"held to 3, ran 3",
	"held to 4, ran 3",
	"held to 7, ran 3",
	"held to 8, ran 3",
]

# No action can happen in `init`: it starts at rest, or every guard is false.
expect bounded_run({ ..stopping([]), init: Solve.Uint.from_u8(3) }, { depth: 4 }) == "vacuous"
expect bounded_run({ ..stopping([]), actions: [dead_clear] }, { depth: 4 }) == "vacuous"

# One dead action among live ones, as `prove_inductive` reports it.
expect bounded_run(stopping([dead_clear]), { depth: 4 }) == "dead action 1"
expect bounded_run(stopping([dead_clear]), { depth: 4, vacuity: Ignore }) == "held to 4, ran 3"
expect match Model.prove_inductive(stopping([dead_clear]), {}) {
	Ok(VacuousAction({ action_index: 1, effort: _ })) => Bool.True
	_ => Bool.False
}

# A broken rule comes before a dead action.
expect bounded_run({ ..stopping([dead_clear]), rules: [Model.always("at most one", |s| s.lte(1))] }, { depth: 4 }) == "violated at 2"

## A proof about a machine that cannot leave `init` tests nothing, so both
## induction engines say `Vacuous`. When some action can happen there, they name
## the ones that no short run was found to take.
expect {
	up = Model.symbolic_action(Reset, |s| s.eq(0), |_| Solve.Uint.from_u8(1))
	# Two is allowed by the rule below, and no run reaches it.
	apart = Model.symbolic_action(Reset, |s| s.eq(2), |s| s)
	parameterized = |least| Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, _| s.gte(least),
		step: |s, _| s,
	})
	on = |from, to| Model.symbolic_action(Reset, |s| s.eq(from), |_| Solve.Uint.from_u8(to))
	# Each state wants its own number, and a run is only ever in the first.
	picky = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => Solve.any([s.eq(1).both(d.eq(7)), s.eq(2).both(d.eq(9))])
			Reset => Solve.truth(Bool.False)
		},
		step: |s, _| s,
	})
	proofs = |actions, dead_guards| {
		machine = tiny_machine(actions, [Model.always("at most two", |s| s.lte(2))])
		one = match if (dead_guards == Named) Model.prove_inductive(machine, {}) else Model.prove_inductive(machine, { vacuity: Ignore }) {
			Ok(Vacuous({ reason: NoStep, .. })) => "vacuous"
			Ok(VacuousAction({ action_index, .. })) => "dead ${action_index.to_str()}"
			Ok(Proved({ not_reached, looked_within, .. })) => if (not_reached.is_empty()) "all reached" else "${Str.inspect(not_reached)} ${Str.inspect(looked_within)}"
			_ => "other"
		}
		many = match if (dead_guards == Named) Model.prove_k_inductive(machine, { max_k: 2 }) else Model.prove_k_inductive(machine, { max_k: 2, vacuity: Ignore }) {
			Ok(Vacuous({ reason: NoStep, .. })) => "vacuous"
			Ok(VacuousAction({ action_index, .. })) => "dead ${action_index.to_str()}"
			Ok(Proved({ not_reached, looked_within, .. })) => if (not_reached.is_empty()) "all reached" else "${Str.inspect(not_reached)} ${Str.inspect(looked_within)}"
			_ => "other"
		}
		(one, many)
	}
	both = |said| (said, said)

	proofs([up], Named) == both("all reached")
		and proofs([up, apart], Named) == both("[1] AllSteps")
		and proofs([on(0, 1), on(1, 2), apart], Named) == both("all reached")
		and proofs([up, picky, apart], Named) == both("[2] Steps(4)")
		and proofs([up, parameterized(0)], Named) == both("all reached")
		and proofs([up, parameterized(1)], Named) == both("all reached")
		and proofs([up, on(1, 2), apart], Named) == both("all reached")
		and proofs([up, picky], Named) == both("all reached")
		and proofs([], Named) == both("vacuous")
		and proofs([apart], Named) == both("vacuous")
		and proofs([apart, parameterized(1)], Named) == both("vacuous")
		and proofs([up, parameterized(3)], Named) == both("dead 1")
		and proofs([up, parameterized(1)], Skipped) == both("all reached")
		and proofs([up, parameterized(3)], Skipped) == both("[1] Steps(4)")
		and proofs([parameterized(3)], Skipped) == both("vacuous")
}

## A count that runs for longer than the search follows says how far it looked,
## and a goal's witness counts as a run that takes the action.
expect {
	tick = Model.symbolic_action(Reset, |s| s.lt(100), |s| s + 1)
	capped = Model.always("at most a hundred", |s| s.lte(100))
	late = tiny_machine([tick, Model.symbolic_action(Reset, |s| s.eq(70), |s| s)], [capped])
	at_six = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, _| s.eq(6),
		step: |s, _| s,
	})
	near = tiny_machine(
		[tick, at_six],
		[
			capped,
			Model.step_sometimes(
				"counts from six",
				|{ before: _, event, after: _ }| match event {
					Inc(_) => Solve.truth(Bool.True)
					Reset => Solve.truth(Bool.False)
				},
			),
		],
	)
	said = |found| match found {
		Ok(Proved({ not_reached, looked_within, .. })) => if (not_reached.is_empty()) "all reached" else "${Str.inspect(not_reached)} ${Str.inspect(looked_within)}"
		_ => "other"
	}
	said(Model.prove_inductive(late, {})) == "[1] Steps(64)" and said(Model.prove_inductive(near, { vacuity: Ignore, check_goals: CheckWithin(7) })) == "all reached" and said(Model.prove_inductive(near, { vacuity: Ignore })) == "[1] Steps(4)"
}
