## Symbolic bounded model checking, 1-step and k-step proved induction, and
## symbolic goal witness synthesis backed by `Solve`. Internal module re-exported
## by `Model`.
import Solve

SymbolicModel := [].{

	## One guarded symbolic transition.
	## - Unit events (no payload): `Model.symbolic_action(Tag, guard, step)`.
	## - Parameterized events: `Model.symbolic_action_with({ event, guard, step, progress_witness })`.
	Action(state, event) : {
		event : Solve.Vars(event),
		is_unit : Bool,
		guard : state, event -> Solve.Claim,
		step : state, event -> state,
		progress_witness : [None, Witness(state -> event)],
	}

	Transition(state, event) : { before : state, event : event, after : state }

	NamedRule(subject, truth) : { id : U64, name : Str, test : subject -> truth }

	SortedRules(state, event, truth) : {
		always : List(NamedRule(state, truth)),
		goals : List(NamedRule(state, truth)),
		rest : List(NamedRule(state, truth)),
		step_always : List(NamedRule(Transition(state, event), truth)),
		step_goals : List(NamedRule(Transition(state, event), truth)),
		unsupported : List({ name : Str, kind : Str }),
	}

	Machine(state, event) : {
		state_domain : Solve.Domain(state),
		event_domains : List(Solve.Domain(event)),
		vars : Solve.Vars(state),
		init : state,
		same : state, state -> Solve.Claim,
		choose : Solve.Claim, state, state -> state,
		share : state -> state,
		actions : List(Action(state, event)),
		rules : SortedRules(state, event, Solve.Claim),
	}

	Problem : [
		UnsupportedRule({ name : Str, kind : Str }),
		DuplicateRule(Str),
		UnsupportedStateDomain,
		UnsupportedEventDomain(U64),
		InitialStateOutsideDomain,
		UnreachedGoal({ name : Str, depth : U64 }),
		ParameterizedAtRest(U64),
		ParameterizedBoundedEvent(U64),
		TooManyActions(U64),
		Overflow,
		DivByZero,
		OutOfBounds,
		WidthMismatch({ left : U8, right : U8 }),
		LiteralTooLarge({ literal : U64, width : U8 }),
		BadWidth(U8),
		BadRange({ lo : U64, hi : U64, width : U8 }),
		Unbound(U64),
		NoSuchExtra(U64),
		UnreferencedSymbolic,
		Malformed,
		GaveUp(Solve.Effort),
		Solver([ZeroLiteral, LiteralOutOfRange(I32), UnknownVariable(I32), VariableLimit]),
		InvalidProof(U64),
		Disagreement,
	]

	## - `Proved`: every rule holds in every reachable state. `not_reached`
	##   lists the index of each action that no run was found to take.
	##   `Steps(n)` says that every run of at most `n` steps was looked at, so
	##   a longer one may still take it. `AllSteps` says that every state a
	##   run can reach was visited, so no run takes it.
	## - `Vacuous`: no action can happen in `init`, so no rule was tested.
	## - `VacuousAction`: no state that satisfies the `always` rules enables
	##   this action.
	InductionVerdict(state, event) : [
		Proved({ actions_checked : U64, not_reached : List(U64), looked_within : [Steps(U64), AllSteps], effort : Solve.Effort }),
		Vacuous({ reason : [NoStep], effort : Solve.Effort }),
		VacuousAction({ action_index : U64, effort : Solve.Effort }),
		BaseViolated({ rule : Str, state : state }),
		BaseCrashes({ rule : Str, state : state }),
		BaseDeadlock({ rule : Str, state : state }),
		NotInductive({ rule : Str, state : state, event : event }),
		StepCrashes({ origin : [Guard, Step, Rule(Str)], state : state, event : event }),
		Stuck({ rule : Str, state : state }),
		WeakProgressWitness({ action_index : U64, state : state, missed_event : event }),
		GaveUp({ phase : [Step(U64), Rest, ConfirmWitness(U64), Vacuity(U64)], effort : Solve.Effort }),
	]

	## - `Holds`: no run of at most `depth` steps breaks a rule. `longest_run`
	##   is the length of the longest run the solver found, so a machine that
	##   always stops earlier shows it.
	## - `Vacuous`: no action can happen in `init`, so no rule was tested.
	## - `VacuousAction`: no state that satisfies the `always` rules enables
	##   this action.
	BmcVerdict(state, event) : [
		Holds({ depth : U64, longest_run : U64, effort : Solve.Effort }),
		Vacuous({ reason : [NoStep], effort : Solve.Effort }),
		VacuousAction({ action_index : U64, effort : Solve.Effort }),
		Violated({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
		Deadlock({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
		Crashes({ depth : U64, trace : List(event), states : List(state) }),
		WeakProgressWitness({ depth : U64, action_index : U64, trace : List(event), states : List(state), missed_event : event }),
		GaveUp({ depth : U64, phase : [Step, Rest, ConfirmWitness(U64), Vacuity(U64)], effort : Solve.Effort }),
	]

	## `Proved`, `Vacuous` and `VacuousAction` mean what they mean in
	## [`InductionVerdict`](#SymbolicModel.InductionVerdict).
	KInductionVerdict(state, event) : [
		Proved({ k : U64, not_reached : List(U64), looked_within : [Steps(U64), AllSteps], effort : Solve.Effort }),
		Vacuous({ reason : [NoStep], effort : Solve.Effort }),
		VacuousAction({ action_index : U64, effort : Solve.Effort }),
		Violated({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
		Deadlock({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
		Crashes({ depth : U64, trace : List(event), states : List(state) }),
		NotInductive({ k : U64, rule : Str, trace : List(event), states : List(state) }),
		InductiveCrashes({ k : U64, trace : List(event), states : List(state) }),
		Stuck({ k : U64, rule : Str, trace : List(event), states : List(state) }),
		WeakProgressWitness({ k : U64, phase : [Base(U64), Step], action_index : U64, trace : List(event), states : List(state), missed_event : event }),
		GaveUp({ k : U64, phase : [Base, Step, Rest, ConfirmWitness(U64), Vacuity(U64)], effort : Solve.Effort }),
	]

	GoalVerdict(state, event) : [
		Reached({ depth : U64, trace : List(event), states : List(state) }),
		Unreached({ depth : U64 }),
		NoSuchGoal,
		GaveUp({ depth : U64, effort : Solve.Effort }),
	]

	ClaimMetric : {
		name : Str,
		query_kind : Str,
		verdict : Str,
		budget : U64,
		bits : U64,
		vars : U64,
		clauses : U64,
		effort : Solve.Effort,
		certified : Bool,
		proof_steps : Try(U64, [NotCertified]),
		vacuous : Bool,
		vacuity_status : Str,
		necessity_status : Str,
		certify_requested : Bool,
	}

	ActionVacuity(event) : {
		action_index : U64,
		event_sample : [Sample(event), NoSample],
		status : [Satisfiable, Vacuous],
	}

	GoalCheck(state, event) : {
		name : Str,
		verdict : GoalVerdict(state, event),
	}

	## Configuration for [`action_with`](#SymbolicModel.action_with).
	ActionConfig(state, event) := {
		event : Solve.Vars(event),
		guard : state, event -> Solve.Claim,
		step : state, event -> state,
		progress_witness : [None, Witness(state -> event)] ?? None,
	}

	## Options for 1-step symbolic induction.
	InductiveOptions := {
		budget : U64 ?? Solve.default_budget,
		certify : Solve.Certify ?? Off,
		vacuity : [Check, Ignore] ?? Check,
		check_goals : [Ignore, CheckWithin(U64)] ?? Ignore,
	}

	## Horizon, budget, certification, vacuity, and goal options for symbolic bounded model checking.
	BmcOptions := {
		depth : U64,
		budget : U64 ?? Solve.default_budget,
		certify : Solve.Certify ?? Off,
		vacuity : [Check, Ignore] ?? Check,
		check_goals : [Ignore, CheckWithin(U64)] ?? Ignore,
	}

	## Bound, budget, certification, vacuity, and goal options for k-step induction.
	KInductiveOptions := {
		max_k : U64,
		budget : U64 ?? Solve.default_budget,
		certify : Solve.Certify ?? Off,
		vacuity : [Check, Ignore] ?? Check,
		check_goals : [Ignore, CheckWithin(U64)] ?? Ignore,
	}

	## Horizon, budget, and certification options for symbolic goal witness synthesis.
	GoalOptions := {
		depth : U64,
		budget : U64 ?? Solve.default_budget,
		certify : Solve.Certify ?? Off,
	}

	action : event, (state -> Solve.Claim), (state -> state) -> Action(state, event)
	action = |ev, guard, step| {
		event: solve_pure(ev),
		is_unit: Bool.True,
		guard: |s, _| guard(s),
		step: |s, _| step(s),
		progress_witness: None,
	}

	action_with : ActionConfig(state, event) -> Action(state, event)
	action_with = |cfg| {
		event: cfg.event,
		is_unit: Bool.False,
		guard: cfg.guard,
		step: cfg.step,
		progress_witness: cfg.progress_witness,
	}

	prove_inductive : Machine(state, event), InductiveOptions -> Try(InductionVerdict(state, event), Problem)
	prove_inductive = |machine, cfg| {
		res = prove_inductive_with_metrics(machine, cfg)?
		require_goals(res.goals)?
		Ok(res.verdict)
	}

	Counterexample(state, event) : [
		NoCounterexample,
		Counterexample({ rule : Str, states : List(state), trace : List(event) }),
	]

	prove_inductive_with_metrics : Machine(state, event),
	InductiveOptions -> Try(
		{
			verdict : InductionVerdict(state, event),
			claims : List(ClaimMetric),
			counterexample : Counterexample(state, event),
			action_vacuity : List(ActionVacuity(event)),
			goals : List(GoalCheck(state, event)),
		},
		Problem,
	)
	prove_inductive_with_metrics = |machine, cfg| {
		unit_events = validate_machine(machine)?
		rules = machine.rules
		var $tracker = init_tracker(cfg.budget, cfg.certify)
		step_vac_status = match cfg.vacuity {
			Ignore => "ignored"
			Check => "not_applicable"
		}

		# 1. Base case: `init` satisfies every `always` rule without crashing.
		match first_broken_always(rules.always, machine.init) {
			Broken(name) => return Ok({ verdict: BaseViolated({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }), action_vacuity: [], goals: [] })
			Crashed(name) => return Ok({ verdict: BaseCrashes({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }), action_vacuity: [], goals: [] })
			Fine => {}
		}

		# 2. Base deadlock check (if `at_rest` rules exist).
		if !rules.rest.is_empty() {
			if machine.actions.is_empty() {
				match first_broken_always(rules.rest, machine.init) {
					Broken(name) => return Ok({ verdict: BaseDeadlock({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }), action_vacuity: [], goals: [] })
					Crashed(name) => return Ok({ verdict: BaseCrashes({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }), action_vacuity: [], goals: [] })
					Fine => {}
				}
			} else {
				match is_at_rest_claim(machine, unit_events, machine.init).eval() {
					Ok(Bool.True) => match first_broken_always(rules.rest, machine.init) {
						Broken(name) => {
							confirmed = confirm_at_rest(machine, machine.init, $tracker)?
							$tracker = confirmed.tracker
							match confirmed.result {
								ConfirmedRest => return Ok({ verdict: BaseDeadlock({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }), action_vacuity: [], goals: [] })
								MissedWitness({ action_index, missed_event }) =>
									return Ok({ verdict: WeakProgressWitness({ action_index, state: machine.init, missed_event }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }), action_vacuity: [], goals: [] })
								ConfirmGaveUp(action_index) =>
									return Ok({ verdict: GaveUp({ phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample, action_vacuity: [], goals: [] })
							}
						}
						Crashed(name) => return Ok({ verdict: BaseCrashes({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }), action_vacuity: [], goals: [] })
						Fine => {}
					}
					Ok(Bool.False) => {}
					Err(_) => return Ok({ verdict: BaseCrashes({ rule: "at_rest", state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: "at_rest", states: [machine.init], trace: [] }), action_vacuity: [], goals: [] })
				}
			}
		}

		if machine.actions.is_empty() {
			return Ok({ verdict: Vacuous({ reason: NoStep, effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample, action_vacuity: [], goals: [] })
		}

		# 3. Induction step: check each action independently.
		var $checked = 0
		for act in machine.actions {
			if exhausted($tracker) {
				return Ok({ verdict: GaveUp({ phase: Step($checked), effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample, action_vacuity: [], goals: [] })
			}
			vars = { state: machine.vars, event: act.event }.Solve
			claim = |v| {
				after = (act.step)(v.state, v.event)
				premise = Solve.all([all_always(rules.always, v.state), (act.guard)(v.state, v.event)])
				conclusion = Solve.all([
					(machine.state_domain.member)(after),
					all_always(rules.always, after),
					all_step_always(rules.step_always, { before: v.state, event: v.event, after }),
				])
				premise.implies(conclusion)
			}
			ran = run_prove($tracker, "inductive_action_${$checked.to_str()}", "symbolic_inductive", step_vac_status, vars, claim)?
			$tracker = ran.tracker
			match ran.outcome {
				Proved => {
					$checked = $checked + 1
				}
				GaveUp(_) => return Ok({ verdict: GaveUp({ phase: Step($checked), effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample, action_vacuity: [], goals: [] })
				Refuted(v) => {
					after = (act.step)(v.state, v.event)
					rule = if (machine.state_domain.member)(after).eval() == Ok(Bool.False) {
						"state domain"
					} else match first_broken_always(rules.always, after) {
						Broken(name) => name
						_ => match first_broken_step(rules.step_always, { before: v.state, event: v.event, after }) {
							Broken(name) => name
							_ => "unknown"
						}
					}
					return Ok({ verdict: NotInductive({ rule, state: v.state, event: v.event }), claims: $tracker.claims, counterexample: Counterexample({ rule, states: [v.state, after], trace: [v.event] }), action_vacuity: [], goals: [] })
				}
				Crashes(v) => {
					origin = classify_step_crash(machine, rules, act, v.state, v.event)
					rule = match origin {
						Guard => "guard"
						Step => "step"
						Rule(name) => name
					}
					(states, trace) = match origin {
						Guard => ([v.state], [])
						_ => ([v.state, (act.step)(v.state, v.event)], [v.event])
					}
					return Ok({ verdict: StepCrashes({ origin, state: v.state, event: v.event }), claims: $tracker.claims, counterexample: Counterexample({ rule, states, trace }), action_vacuity: [], goals: [] })
				}
			}
		}

		# 4. Deadlock-freedom induction check (if `at_rest` rules exist).
		# Never check vacuity on `inductive_at_rest`: deadlock-free specs require `at_rest` to be UNSAT.
		if !rules.rest.is_empty() {
			if exhausted($tracker) {
				return Ok({ verdict: GaveUp({ phase: Rest, effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample, action_vacuity: [], goals: [] })
			}
			claim = |s| Solve.all([all_always(rules.always, s), is_at_rest_claim(machine, unit_events, s)]).implies(all_rest(rules.rest, s))
			ran = run_prove($tracker, "inductive_at_rest", "symbolic_inductive", "not_applicable", machine.vars, claim)?
			$tracker = ran.tracker
			match ran.outcome {
				Proved => {}
				GaveUp(_) => return Ok({ verdict: GaveUp({ phase: Rest, effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample, action_vacuity: [], goals: [] })
				Refuted(s) => {
					rule = match first_broken_always(rules.rest, s) {
						Broken(name) => name
						_ => "at_rest"
					}
					confirmed = confirm_at_rest(machine, s, $tracker)?
					$tracker = confirmed.tracker
					match confirmed.result {
						ConfirmedRest => return Ok({ verdict: Stuck({ rule, state: s }), claims: $tracker.claims, counterexample: Counterexample({ rule, states: [s], trace: [] }), action_vacuity: [], goals: [] })
						MissedWitness({ action_index, missed_event }) =>
							return Ok({ verdict: WeakProgressWitness({ action_index, state: s, missed_event }), claims: $tracker.claims, counterexample: Counterexample({ rule, states: [s], trace: [] }), action_vacuity: [], goals: [] })
						ConfirmGaveUp(action_index) =>
							return Ok({ verdict: GaveUp({ phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample, action_vacuity: [], goals: [] })
					}
				}
				Crashes(s) => {
					rule = match first_broken_always(rules.rest, s) {
						Crashed(name) => name
						_ => "at_rest"
					}
					return Ok({ verdict: BaseCrashes({ rule, state: s }), claims: $tracker.claims, counterexample: Counterexample({ rule, states: [s], trace: [] }), action_vacuity: [], goals: [] })
				}
			}
		}

		# 5. Per-action guard non-vacuity check (only after safety + at_rest hold).
		action_vacuity = match cfg.vacuity {
			Ignore => []
			Check => {
				vac = check_action_vacuity(machine, unit_events, $tracker)?
				$tracker = vac.tracker
				match vac.outcome {
					AllSatisfiable => vac.results
					FoundVacuous(action_index) =>
						return Ok({
							verdict: VacuousAction({ action_index, effort: $tracker.effort }),
							claims: $tracker.claims,
							counterexample: NoCounterexample,
							action_vacuity: vac.results,
							goals: [],
						})
					VacuityGaveUp(action_index) =>
						return Ok({
							verdict: GaveUp({ phase: Vacuity(action_index), effort: $tracker.effort }),
							claims: $tracker.claims,
							counterexample: NoCounterexample,
							action_vacuity: vac.results,
							goals: [],
						})
				}
			}
		}

		# 6. A guard that some allowed state satisfies may still hold in no run.
		first = first_steps(machine, unit_events, $tracker)?
		$tracker = first.tracker
		if first.none_possible {
			return Ok({ verdict: Vacuous({ reason: NoStep, effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample, action_vacuity, goals: [] })
		}

		# 7. Optional goal witness synthesis under remaining conflict budget.
		goal_res = maybe_check_goals(machine, cfg.check_goals, $tracker)?
		$tracker = goal_res.tracker

		reach = look_for_actions(machine, unit_events, action_vacuity, first.unchecked, goal_res.taken, $tracker)?
		$tracker = reach.tracker

		Ok({
			verdict: Proved({ actions_checked: $checked, not_reached: reach.not_reached, looked_within: reach.looked_within, effort: $tracker.effort }),
			claims: $tracker.claims,
			counterexample: NoCounterexample,
			action_vacuity,
			goals: goal_res.goals,
		})
	}

	bmc : Machine(state, event), BmcOptions -> Try(BmcVerdict(state, event), Problem)
	bmc = |machine, cfg| {
		res = bmc_with_metrics(machine, cfg)?
		require_goals(res.goals)?
		Ok(res.verdict)
	}

	bmc_with_metrics : Machine(state, event),
	BmcOptions -> Try(
		{
			verdict : BmcVerdict(state, event),
			claims : List(ClaimMetric),
			action_vacuity : List(ActionVacuity(event)),
			goals : List(GoalCheck(state, event)),
		},
		Problem,
	)
	bmc_with_metrics = |machine, cfg| {
		depth = cfg.depth
		unit_events = validate_machine(machine)?
		rules = machine.rules
		var $tracker = init_tracker(cfg.budget, cfg.certify)

		zero = check_depth_zero(machine, rules, unit_events, $tracker)?
		$tracker = zero.tracker
		match zero.result {
			OkZero => {}
			ViolatedZero(v) => return Ok({ verdict: Violated(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
			DeadlockZero(v) => return Ok({ verdict: Deadlock(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
			CrashesZero(v) => return Ok({ verdict: Crashes(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
			WeakWitnessZero(v) => return Ok({ verdict: WeakProgressWitness(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
			ConfirmGaveUpZero(action_index) =>
				return Ok({ verdict: GaveUp({ depth: 0, phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
		}

		if depth == 0 {
			goal_res = maybe_check_goals(machine, cfg.check_goals, $tracker)?
			$tracker = goal_res.tracker
			return Ok({ verdict: Holds({ depth, longest_run: 0, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: goal_res.goals })
		}
		if machine.actions.is_empty() {
			return Ok({ verdict: Vacuous({ reason: NoStep, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
		}

		var $d = 1
		while $d <= depth {
			at_d = bmc_at_depth(machine, rules, unit_events, $d, $tracker, "symbolic_bmc")?
			$tracker = at_d.tracker
			match at_d.result {
				OkDepth => {
					$d = $d + 1
				}
				ViolatedDepth(v) => return Ok({ verdict: Violated(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
				DeadlockDepth(v) => return Ok({ verdict: Deadlock(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
				CrashesDepth(v) => return Ok({ verdict: Crashes(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
				WeakWitnessDepth(v) => return Ok({ verdict: WeakProgressWitness(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
				GaveUpDepth(phase) => return Ok({ verdict: GaveUp({ depth: $d, phase, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
			}
		}

		# A bound that no run reaches makes every claim above true of nothing.
		run = longest_run(machine, rules, depth, $tracker)?
		$tracker = run.tracker
		match run.found {
			NoRun => return Ok({ verdict: Vacuous({ reason: NoStep, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
			RunGaveUp => return Ok({ verdict: GaveUp({ depth: 1, phase: Step, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
			RunOf(_) => {}
		}
		action_vacuity = match cfg.vacuity {
			Ignore => []
			Check => {
				vac = check_action_vacuity(machine, unit_events, $tracker)?
				$tracker = vac.tracker
				match vac.outcome {
					AllSatisfiable => vac.results
					FoundVacuous(action_index) =>
						return Ok({ verdict: VacuousAction({ action_index, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: vac.results, goals: [] })
					VacuityGaveUp(action_index) =>
						return Ok({ verdict: GaveUp({ depth, phase: Vacuity(action_index), effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: vac.results, goals: [] })
				}
			}
		}
		length = match run.found {
			RunOf(steps) => steps
			_ => 0
		}
		goal_res = maybe_check_goals(machine, cfg.check_goals, $tracker)?
		$tracker = goal_res.tracker
		Ok({ verdict: Holds({ depth, longest_run: length, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity, goals: goal_res.goals })
	}

	prove_k_inductive : Machine(state, event), KInductiveOptions -> Try(KInductionVerdict(state, event), Problem)
	prove_k_inductive = |machine, cfg| {
		res = prove_k_inductive_with_metrics(machine, cfg)?
		require_goals(res.goals)?
		Ok(res.verdict)
	}

	prove_k_inductive_with_metrics : Machine(state, event),
	KInductiveOptions -> Try(
		{
			verdict : KInductionVerdict(state, event),
			claims : List(ClaimMetric),
			action_vacuity : List(ActionVacuity(event)),
			goals : List(GoalCheck(state, event)),
		},
		Problem,
	)
	prove_k_inductive_with_metrics = |machine, cfg| {
		max_k = cfg.max_k
		if max_k == 0 {
			return Err(Malformed)
		}
		unit_events = validate_machine(machine)?
		rules = machine.rules
		var $tracker = init_tracker(cfg.budget, cfg.certify)
		step_vac_status = match cfg.vacuity {
			Ignore => "ignored"
			Check => "not_applicable"
		}

		# Depth 0 base case.
		zero = check_depth_zero(machine, rules, unit_events, $tracker)?
		$tracker = zero.tracker
		match zero.result {
			OkZero => {}
			ViolatedZero(v) => return Ok({ verdict: Violated(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
			DeadlockZero(v) => return Ok({ verdict: Deadlock(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
			CrashesZero(v) => return Ok({ verdict: Crashes(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
			WeakWitnessZero({ depth: d, action_index, trace, states, missed_event }) =>
				return Ok({ verdict: WeakProgressWitness({ k: 1, phase: Base(d), action_index, trace, states, missed_event }), claims: $tracker.claims, action_vacuity: [], goals: [] })
			ConfirmGaveUpZero(action_index) =>
				return Ok({ verdict: GaveUp({ k: 1, phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
		}

		if machine.actions.is_empty() {
			return Ok({ verdict: Vacuous({ reason: NoStep, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
		}

		var $k = 1
		var $last_step_fail = None

		while $k <= max_k {
			# Base case for depth `k - 1` (for k >= 2; depth 0 was checked above).
			if $k >= 2 {
				base = bmc_at_depth(machine, rules, unit_events, $k - 1, $tracker, "symbolic_k_inductive")?
				$tracker = base.tracker
				match base.result {
					OkDepth => {}
					ViolatedDepth(v) => return Ok({ verdict: Violated(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
					DeadlockDepth(v) => return Ok({ verdict: Deadlock(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
					CrashesDepth(v) => return Ok({ verdict: Crashes(v), claims: $tracker.claims, action_vacuity: [], goals: [] })
					WeakWitnessDepth({ depth: d, action_index, trace, states, missed_event }) =>
						return Ok({ verdict: WeakProgressWitness({ k: $k, phase: Base(d), action_index, trace, states, missed_event }), claims: $tracker.claims, action_vacuity: [], goals: [] })
					GaveUpDepth(ConfirmWitness(action_index)) =>
						return Ok({ verdict: GaveUp({ k: $k, phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
					GaveUpDepth(_) =>
						return Ok({ verdict: GaveUp({ k: $k, phase: Base, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
				}
			}

			# Induction step of length `k`: s_0 -> s_1 -> ... -> s_k.
			# Solve uncertified while searching intermediate k; certify only on the winning UNSAT k*.
			if exhausted($tracker) {
				return Ok({ verdict: GaveUp({ k: $k, phase: Step, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
			}
			vars = { start: machine.vars, choices: Solve.several(step_choice_vars(machine.actions), $k) }.Solve
			depth = $k
			step_claim = |v| {
				var $cur = v.start
				var $visited = [v.start]
				var $premises = [all_always(rules.always, v.start)]
				var $prev = v.start
				var $last_choice = v.choices.first() ?? crash "k >= 1"
				var $t = 0
				for choice in v.choices {
					$premises = $premises.append(chosen_guard(machine.actions, $cur, choice))
					next = chosen_step(machine, $cur, choice)
					if $t + 1 < depth {
						$premises = $premises.append(checked_successor(machine, $cur, choice, next))
						$premises = $premises.append(all_always(rules.always, next))
						$premises = $premises.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
						for earlier in $visited {
							$premises = $premises.append((machine.same)(earlier, next).not())
						}
						$visited = $visited.append(next)
					}
					$prev = $cur
					$cur = next
					$last_choice = choice
					$t = $t + 1
				}
				conclusion = Solve.all([
					checked_successor(machine, $prev, $last_choice, $cur),
					all_always(rules.always, $cur),
					chosen_step_always(machine.actions, rules.step_always, $prev, $last_choice, $cur),
				])
				Solve.all($premises).implies(conclusion)
			}

			step_name = "k_inductive_step_${$k.to_str()}"
			step_budget = $tracker.remaining
			step_probe = solve_prove_detailed_with(vars, step_claim, { budget: step_budget, certify: Off }).map_err(map_problem)?
			match step_probe.outcome {
				GaveUp(_) => {
					$tracker = record_prove_result($tracker, step_name, "symbolic_k_inductive", step_vac_status, step_budget, Off, step_probe)
					return Ok({ verdict: GaveUp({ k: $k, phase: Step, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
				}
				Refuted(v) => {
					$tracker = record_prove_result($tracker, step_name, "symbolic_k_inductive", step_vac_status, step_budget, Off, step_probe)
					rebuilt = reconstruct_trace(machine, v.start, v.choices)
					rule = blame_trace(machine, rebuilt.states, rebuilt.trace)
					$last_step_fail = Refuted({ rule, trace: rebuilt.trace, states: rebuilt.states })
				}
				Crashes(v) => {
					$tracker = record_prove_result($tracker, step_name, "symbolic_k_inductive", step_vac_status, step_budget, Off, step_probe)
					rebuilt = reconstruct_trace(machine, v.start, v.choices)
					$last_step_fail = Crashed({ trace: rebuilt.trace, states: rebuilt.states })
				}
				Proved => {
					if rules.rest.is_empty() {
						# Winning k* found: certify step_claim now if requested.
						match finalize_winning_prove($tracker, step_name, "symbolic_k_inductive", step_vac_status, vars, step_claim, step_probe, step_budget)? {
							FinalizedGaveUp(next_t) =>
								return Ok({ verdict: GaveUp({ k: $k, phase: Step, effort: next_t.effort }), claims: next_t.claims, action_vacuity: [], goals: [] })
							FinalizedProved(next_t) => {
								$tracker = next_t
								return finish_k_inductive_proved(machine, unit_events, cfg, $k, $tracker)
							}
						}
					} else {
						# Deduct probe effort before checking `at_rest` at this k.
						tracker_after_step_probe = consume_effort($tracker, step_probe.effort)
						if exhausted(tracker_after_step_probe) {
							$tracker = record_prove_result($tracker, step_name, "symbolic_k_inductive", step_vac_status, step_budget, Off, step_probe)
							return Ok({ verdict: GaveUp({ k: $k, phase: Rest, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
						}
						# Check `at_rest(s_k)` strictly at `s_k` after k valid steps (base checked 0..=k-1).
						rest_claim = |v| {
							var $cur = v.start
							var $visited = [v.start]
							var $premises = [all_always(rules.always, v.start)]
							var $t = 0
							for choice in v.choices {
								$premises = $premises.append(chosen_guard(machine.actions, $cur, choice))
								next = chosen_step(machine, $cur, choice)
								$premises = $premises.append(checked_successor(machine, $cur, choice, next))
								$premises = $premises.append(all_always(rules.always, next))
								$premises = $premises.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
								if $t + 1 < depth {
									for earlier in $visited {
										$premises = $premises.append((machine.same)(earlier, next).not())
									}
									$visited = $visited.append(next)
								}
								$cur = next
								$t = $t + 1
							}
							$premises = $premises.append(is_at_rest_claim(machine, unit_events, $cur))
							Solve.all($premises).implies(all_rest(rules.rest, $cur))
						}
						rest_name = "k_inductive_rest_${$k.to_str()}"
						rest_budget = tracker_after_step_probe.remaining
						rest_probe = solve_prove_detailed_with(vars, rest_claim, { budget: rest_budget, certify: Off }).map_err(map_problem)?
						match rest_probe.outcome {
							Proved => {
								# Winning k* found: certify both step_claim and rest_claim.
								match finalize_winning_prove($tracker, step_name, "symbolic_k_inductive", step_vac_status, vars, step_claim, step_probe, step_budget)? {
									FinalizedGaveUp(next_t) =>
										return Ok({ verdict: GaveUp({ k: $k, phase: Step, effort: next_t.effort }), claims: next_t.claims, action_vacuity: [], goals: [] })
									FinalizedProved(step_done_t) => {
										match finalize_winning_prove(step_done_t, rest_name, "symbolic_k_inductive", "not_applicable", vars, rest_claim, rest_probe, rest_budget)? {
											FinalizedGaveUp(next_t) =>
												return Ok({ verdict: GaveUp({ k: $k, phase: Rest, effort: next_t.effort }), claims: next_t.claims, action_vacuity: [], goals: [] })
											FinalizedProved(rest_done_t) => {
												$tracker = rest_done_t
												return finish_k_inductive_proved(machine, unit_events, cfg, $k, $tracker)
											}
										}
									}
								}
							}
							GaveUp(_) => {
								$tracker = record_prove_result($tracker, step_name, "symbolic_k_inductive", step_vac_status, step_budget, Off, step_probe)
								$tracker = record_prove_result($tracker, rest_name, "symbolic_k_inductive", "not_applicable", rest_budget, Off, rest_probe)
								return Ok({ verdict: GaveUp({ k: $k, phase: Rest, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
							}
							Refuted(v) => {
								$tracker = record_prove_result($tracker, step_name, "symbolic_k_inductive", step_vac_status, step_budget, Off, step_probe)
								$tracker = record_prove_result($tracker, rest_name, "symbolic_k_inductive", "not_applicable", rest_budget, Off, rest_probe)
								rebuilt = reconstruct_trace(machine, v.start, v.choices)
								last_state = rebuilt.states.last() ?? v.start
								rule = match first_broken_always(rules.rest, last_state) {
									Broken(name) => name
									_ => "at_rest"
								}
								confirmed = confirm_at_rest(machine, last_state, $tracker)?
								$tracker = confirmed.tracker
								match confirmed.result {
									ConfirmedRest => {
										$last_step_fail = RestStuck({ rule, trace: rebuilt.trace, states: rebuilt.states })
									}
									MissedWitness({ action_index, missed_event }) => {
										$last_step_fail = WeakWitness({ action_index, trace: rebuilt.trace, states: rebuilt.states, missed_event })
									}
									ConfirmGaveUp(action_index) =>
										return Ok({ verdict: GaveUp({ k: $k, phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims, action_vacuity: [], goals: [] })
								}
							}
							Crashes(v) => {
								$tracker = record_prove_result($tracker, step_name, "symbolic_k_inductive", step_vac_status, step_budget, Off, step_probe)
								$tracker = record_prove_result($tracker, rest_name, "symbolic_k_inductive", "not_applicable", rest_budget, Off, rest_probe)
								rebuilt = reconstruct_trace(machine, v.start, v.choices)
								$last_step_fail = Crashed({ trace: rebuilt.trace, states: rebuilt.states })
							}
						}
					}
				}
			}

			$k = $k + 1
		}

		verdict = match $last_step_fail {
			Refuted(f) => NotInductive({ k: max_k, rule: f.rule, trace: f.trace, states: f.states })
			Crashed(f) => InductiveCrashes({ k: max_k, trace: f.trace, states: f.states })
			RestStuck(f) => Stuck({ k: max_k, rule: f.rule, trace: f.trace, states: f.states })
			WeakWitness(f) => WeakProgressWitness({ k: max_k, phase: Step, action_index: f.action_index, trace: f.trace, states: f.states, missed_event: f.missed_event })
			None => return Err(Malformed)
		}
		Ok({ verdict, claims: $tracker.claims, action_vacuity: [], goals: [] })
	}

	find_goal : Machine(state, event), Str, GoalOptions -> Try(GoalVerdict(state, event), Problem)
	find_goal = |machine, goal_name, cfg| {
		res = find_goal_with_metrics(machine, goal_name, cfg)?
		Ok(res.verdict)
	}

	find_goal_with_metrics : Machine(state, event), Str, GoalOptions -> Try({ verdict : GoalVerdict(state, event), claims : List(ClaimMetric), effort : Solve.Effort }, Problem)
	find_goal_with_metrics = |machine, goal_name, cfg| {
		_ = validate_machine(machine)?
		tracker0 = init_tracker(cfg.budget, cfg.certify)
		res = find_goal_with_tracker(machine, goal_name, cfg.depth, tracker0)?
		Ok({ verdict: res.verdict, claims: res.tracker.claims, effort: res.tracker.effort })
	}

	## Validate structural domains and rule identity without solving.
	validate_domains : Machine(state, event) -> Try({}, Problem)
	validate_domains = |machine| {
		rules = machine.rules
		names = rules.always.map(|r| r.name).concat(rules.step_always.map(|r| r.name)).concat(rules.rest.map(|r| r.name)).concat(ordered_goal_names(rules))
		var $seen = Set.empty()
		for name in names {
			if $seen.contains(name) {
				return Err(DuplicateRule(name))
			}
			$seen = $seen.insert(name)
		}
		_ = Solve.size(machine.vars, |_| Solve.truth(Bool.True)).map_err(map_problem)?
		if !machine.state_domain.valid {
			return Err(UnsupportedStateDomain)
		}
		if !(machine.state_domain.member)(machine.init).eval().map_err(map_problem)? {
			return Err(InitialStateOutsideDomain)
		}
		var $idx = 0.U64
		for act in machine.actions {
			sz = Solve.size(act.event, |_| Solve.truth(Bool.True)).map_err(map_problem)?
			if act.is_unit and sz.free_variables > 0 {
				return Err(ParameterizedAtRest($idx))
			}
			domain = machine.event_domains.get($idx) ?? crash "one domain per action"
			if !domain.valid {
				return Err(UnsupportedEventDomain($idx))
			}
			$idx = $idx + 1
		}
		Ok({})
	}

	map_solve_problem : Solve.Problem -> Problem
	map_solve_problem = map_problem

	at_rest_claim : Machine(state, event), List([Unit(event), NonUnit]), state -> Solve.Claim
	at_rest_claim = is_at_rest_claim
}

# -- Solve bridge ------------------------------------------------------------

solve_pure : v -> Solve.Vars(v)
solve_pure = |val| Solve.pure(val)

solve_extract_pure : Solve.Vars(v) -> Try(v, Solve.Problem)
solve_extract_pure = |vars| Solve.extract_pure(vars)

solve_has_bounded_decls : Solve.Vars(v) -> Bool
solve_has_bounded_decls = |vars| Solve.has_bounded_decls(vars)

ProveDetailedResult(v) : {
	outcome : [Proved, Refuted(v), Crashes(v), GaveUp(Solve.Effort)],
	effort : Solve.Effort,
	bits : U64,
	vars : U64,
	clauses : U64,
	definitions : U64,
	certified : Bool,
	proof_steps : Try(U64, [NotCertified]),
}

FindDetailedResult(v) : {
	outcome : [Found(v), None, GaveUp(Solve.Effort)],
	effort : Solve.Effort,
	bits : U64,
	vars : U64,
	clauses : U64,
	definitions : U64,
	certified : Bool,
	proof_steps : Try(U64, [NotCertified]),
}

solve_prove_detailed_with : Solve.Vars(v), (v -> Solve.Claim), Solve.DetailedOptions -> Try(ProveDetailedResult(v), Solve.Problem)
solve_prove_detailed_with = |vars, claim, opts| {
	# The guards of a step have their own query for whether they can hold, so
	# the search for values that satisfy the premises is off here.
	res = Solve.prove_detailed_with(vars, claim, { budget: opts.budget, certify: opts.certify, check_premises: Bool.False })?
	outcome = match res.outcome {
		Proved => Proved
		Refuted(v) => Refuted(v)
		Crashes(v) => Crashes(v)
		GaveUp(spent) => GaveUp(spent)
		Vacuous(_) | Incomplete(_) => return Err(Malformed)
	}
	Ok({
		outcome,
		effort: res.effort,
		bits: res.bits,
		vars: res.vars,
		clauses: res.clauses,
		definitions: res.definitions,
		certified: res.certified,
		proof_steps: res.proof_steps,
	})
}

solve_find_detailed_with : Solve.Vars(v), (v -> Solve.Claim), Solve.DetailedOptions -> Try(FindDetailedResult(v), Solve.Problem)
solve_find_detailed_with = |vars, claim, opts| Solve.find_detailed_with(vars, claim, opts)

# -- Budget & effort tracking ------------------------------------------------

zero_effort : Solve.Effort
zero_effort = { conflicts: 0, decisions: 0, propagations: 0, restarts: 0 }

add_effort : Solve.Effort, Solve.Effort -> Solve.Effort
add_effort = |a, b| {
	conflicts: a.conflicts + b.conflicts,
	decisions: a.decisions + b.decisions,
	propagations: a.propagations + b.propagations,
	restarts: a.restarts + b.restarts,
}

Tracker : {
	remaining : U64,
	calls : U64,
	certify : Solve.Certify,
	effort : Solve.Effort,
	claims : List(SymbolicModel.ClaimMetric),
}

init_tracker : U64, Solve.Certify -> Tracker
init_tracker = |budget, certify| { remaining: budget, calls: 0, certify, effort: zero_effort, claims: [] }

exhausted : Tracker -> Bool
exhausted = |t| t.calls > 0 and t.remaining == 0

consume_effort : Tracker, Solve.Effort -> Tracker
consume_effort = |t, spent| {
	remaining = if spent.conflicts >= t.remaining {
		0
	} else {
		t.remaining - spent.conflicts
	}
	{
		remaining,
		calls: t.calls + 1,
		certify: t.certify,
		effort: add_effort(t.effort, spent),
		claims: t.claims,
	}
}

prove_certify_requested : Solve.Certify, U64 -> Bool
prove_certify_requested = |mode, clauses| match mode {
	Always => Bool.True
	Off => Bool.False
	Auto => clauses <= Solve.auto_certify_max_clauses
}

record_metric : Tracker, SymbolicModel.ClaimMetric, Solve.Effort -> Tracker
record_metric = |t, metric, spent| {
	after = consume_effort(t, spent)
	{ ..after, claims: after.claims.append(metric) }
}

record_prove_result : Tracker, Str, Str, Str, U64, Solve.Certify, ProveDetailedResult(v) -> Tracker
record_prove_result = |t, name, query_kind, vacuity_status, budget, certify, res| {
	verdict = match res.outcome {
		Proved => "Proved"
		Refuted(_) => "Refuted"
		Crashes(_) => "Crashes"
		GaveUp(_) => "GaveUp"
	}
	metric : SymbolicModel.ClaimMetric
	metric = {
		name,
		query_kind,
		verdict,
		budget,
		bits: res.bits,
		vars: res.vars,
		clauses: res.clauses,
		effort: res.effort,
		certified: res.certified,
		proof_steps: res.proof_steps,
		vacuous: Bool.False,
		vacuity_status,
		necessity_status: "not_checked",
		certify_requested: prove_certify_requested(certify, res.clauses),
	}
	record_metric(t, metric, res.effort)
}

run_prove : Tracker, Str, Str, Str, Solve.Vars(v), (v -> Solve.Claim) -> Try({ outcome : [Proved, Refuted(v), Crashes(v), GaveUp(Solve.Effort)], tracker : Tracker }, SymbolicModel.Problem)
run_prove = |tracker, name, query_kind, vacuity_status, vars, claim| {
	budget = tracker.remaining
	res = solve_prove_detailed_with(vars, claim, { budget, certify: tracker.certify }).map_err(map_problem)?
	next_tracker = record_prove_result(tracker, name, query_kind, vacuity_status, budget, tracker.certify, res)
	Ok({ outcome: res.outcome, tracker: next_tracker })
}

run_find : Tracker, Str, Str, Solve.Vars(v), (v -> Solve.Claim) -> Try({ outcome : [Found(v), None, GaveUp(Solve.Effort)], tracker : Tracker }, SymbolicModel.Problem)
run_find = |tracker, name, query_kind, vars, claim| {
	budget = tracker.remaining
	res = solve_find_detailed_with(vars, claim, { budget, certify: tracker.certify }).map_err(map_problem)?
	verdict = match res.outcome {
		Found(_) => "Found"
		None => "None"
		GaveUp(_) => "GaveUp"
	}
	metric : SymbolicModel.ClaimMetric
	metric = {
		name,
		query_kind,
		verdict,
		budget,
		bits: res.bits,
		vars: res.vars,
		clauses: res.clauses,
		effort: res.effort,
		certified: res.certified,
		proof_steps: res.proof_steps,
		vacuous: Bool.False,
		vacuity_status: "not_applicable",
		necessity_status: "not_checked",
		certify_requested: tracker.certify == Always or res.certified,
	}
	next_tracker = record_metric(tracker, metric, res.effort)
	Ok({ outcome: res.outcome, tracker: next_tracker })
}

run_find_vacuity : Tracker, Str, Solve.Vars(v), (v -> Solve.Claim) -> Try({ outcome : [Found(v), None, GaveUp(Solve.Effort)], tracker : Tracker }, SymbolicModel.Problem)
run_find_vacuity = |tracker, name, vars, claim| {
	budget = tracker.remaining
	res = solve_find_detailed_with(vars, claim, { budget, certify: tracker.certify }).map_err(map_problem)?
	(verdict, vacuous, vacuity_status) = match res.outcome {
		Found(_) => ("Found", Bool.False, "checked_witnessed")
		None => ("Vacuous", Bool.True, "vacuous")
		GaveUp(_) => ("GaveUp", Bool.False, "not_applicable")
	}
	metric : SymbolicModel.ClaimMetric
	metric = {
		name,
		query_kind: "symbolic_guard_vacuity",
		verdict,
		budget,
		bits: res.bits,
		vars: res.vars,
		clauses: res.clauses,
		effort: res.effort,
		certified: res.certified,
		proof_steps: res.proof_steps,
		vacuous,
		vacuity_status,
		necessity_status: "not_checked",
		certify_requested: tracker.certify == Always or res.certified,
	}
	next_tracker = record_metric(tracker, metric, res.effort)
	Ok({ outcome: res.outcome, tracker: next_tracker })
}

finalize_winning_prove : Tracker, Str, Str, Str, Solve.Vars(v), (v -> Solve.Claim), ProveDetailedResult(v), U64 -> Try([FinalizedProved(Tracker), FinalizedGaveUp(Tracker)], SymbolicModel.Problem)
finalize_winning_prove = |tracker, name, query_kind, vacuity_status, vars, claim, probe, probe_budget| {
	should_replay = match tracker.certify {
		Off => Bool.False
		Always => Bool.True
		Auto => probe.clauses <= Solve.auto_certify_max_clauses and probe.effort.conflicts <= Solve.auto_certify_max_conflicts
	}
	if !should_replay {
		return Ok(FinalizedProved(record_prove_result(tracker, name, query_kind, vacuity_status, probe_budget, Off, probe)))
	}
	after_probe = consume_effort(tracker, probe.effort)
	if exhausted(after_probe) {
		if tracker.certify == Always {
			metric : SymbolicModel.ClaimMetric
			metric = {
				name,
				query_kind,
				verdict: "GaveUp",
				budget: probe_budget,
				bits: probe.bits,
				vars: probe.vars,
				clauses: probe.clauses,
				effort: probe.effort,
				certified: Bool.False,
				proof_steps: Err(NotCertified),
				vacuous: Bool.False,
				vacuity_status,
				necessity_status: "not_checked",
				certify_requested: Bool.True,
			}
			return Ok(FinalizedGaveUp({ ..after_probe, claims: after_probe.claims.append(metric) }))
		}
		return Ok(FinalizedProved(record_prove_result(tracker, name, query_kind, vacuity_status, probe_budget, Off, probe)))
	}
	cert_res = solve_prove_detailed_with(vars, claim, { budget: after_probe.remaining, certify: tracker.certify }).map_err(map_problem)?
	combined_effort = add_effort(probe.effort, cert_res.effort)
	match cert_res.outcome {
		Proved => {
			metric : SymbolicModel.ClaimMetric
			metric = {
				name,
				query_kind,
				verdict: "Proved",
				budget: probe_budget,
				bits: cert_res.bits,
				vars: cert_res.vars,
				clauses: cert_res.clauses,
				effort: combined_effort,
				certified: cert_res.certified,
				proof_steps: cert_res.proof_steps,
				vacuous: Bool.False,
				vacuity_status,
				necessity_status: "not_checked",
				certify_requested: Bool.True,
			}
			Ok(FinalizedProved(record_metric(after_probe, metric, cert_res.effort)))
		}
		Refuted(_) | Crashes(_) => Err(Disagreement)
		GaveUp(_) => if tracker.certify == Always {
			metric : SymbolicModel.ClaimMetric
			metric = {
				name,
				query_kind,
				verdict: "GaveUp",
				budget: probe_budget,
				bits: cert_res.bits,
				vars: cert_res.vars,
				clauses: cert_res.clauses,
				effort: combined_effort,
				certified: Bool.False,
				proof_steps: Err(NotCertified),
				vacuous: Bool.False,
				vacuity_status,
				necessity_status: "not_checked",
				certify_requested: Bool.True,
			}
			Ok(FinalizedGaveUp(record_metric(after_probe, metric, cert_res.effort)))
		} else {
			metric : SymbolicModel.ClaimMetric
			metric = {
				name,
				query_kind,
				verdict: "Proved",
				budget: probe_budget,
				bits: probe.bits,
				vars: probe.vars,
				clauses: probe.clauses,
				effort: combined_effort,
				certified: Bool.False,
				proof_steps: Err(NotCertified),
				vacuous: Bool.False,
				vacuity_status,
				necessity_status: "not_checked",
				certify_requested: Bool.True,
			}
			Ok(FinalizedProved(record_metric(after_probe, metric, cert_res.effort)))
		}
	}
}

finish_k_inductive_proved : SymbolicModel.Machine(state, event),
List([Unit(event), NonUnit]),
SymbolicModel.KInductiveOptions,
U64,
Tracker -> Try(
	{
		verdict : SymbolicModel.KInductionVerdict(state, event),
		claims : List(SymbolicModel.ClaimMetric),
		action_vacuity : List(SymbolicModel.ActionVacuity(event)),
		goals : List(SymbolicModel.GoalCheck(state, event)),
	},
	SymbolicModel.Problem,
)
finish_k_inductive_proved = |machine, unit_events, cfg, k, tracker| {
	var $tracker = tracker
	# Never check vacuity on simple-path k-induction prefixes or at_rest; check each action guard under `all_always(s)`.
	action_vacuity = match cfg.vacuity {
		Ignore => []
		Check => {
			vac = check_action_vacuity(machine, unit_events, $tracker)?
			$tracker = vac.tracker
			match vac.outcome {
				AllSatisfiable => vac.results
				FoundVacuous(action_index) =>
					return Ok({
						verdict: VacuousAction({ action_index, effort: $tracker.effort }),
						claims: $tracker.claims,
						action_vacuity: vac.results,
						goals: [],
					})
				VacuityGaveUp(action_index) =>
					return Ok({
						verdict: GaveUp({ k, phase: Vacuity(action_index), effort: $tracker.effort }),
						claims: $tracker.claims,
						action_vacuity: vac.results,
						goals: [],
					})
			}
		}
	}
	first = first_steps(machine, unit_events, $tracker)?
	$tracker = first.tracker
	if first.none_possible {
		return Ok({ verdict: Vacuous({ reason: NoStep, effort: $tracker.effort }), claims: $tracker.claims, action_vacuity, goals: [] })
	}
	goal_res = maybe_check_goals(machine, cfg.check_goals, $tracker)?
	$tracker = goal_res.tracker
	reach = look_for_actions(machine, unit_events, action_vacuity, first.unchecked, goal_res.taken, $tracker)?
	$tracker = reach.tracker
	Ok({
		verdict: Proved({ k, not_reached: reach.not_reached, looked_within: reach.looked_within, effort: $tracker.effort }),
		claims: $tracker.claims,
		action_vacuity,
		goals: goal_res.goals,
	})
}

check_action_vacuity : SymbolicModel.Machine(state, event),
List([Unit(event), NonUnit]),
Tracker -> Try(
	{
		outcome : [AllSatisfiable, FoundVacuous(U64), VacuityGaveUp(U64)],
		results : List(SymbolicModel.ActionVacuity(event)),
		tracker : Tracker,
	},
	SymbolicModel.Problem,
)
check_action_vacuity = |machine, unit_events, tracker| {
	rules = machine.rules
	var $tracker = tracker
	var $results = List.with_capacity(machine.actions.len())
	var $idx = 0
	for act in machine.actions {
		if exhausted($tracker) {
			return Ok({ outcome: VacuityGaveUp($idx), results: $results, tracker: $tracker })
		}
		vars = { state: machine.vars, event: act.event }.Solve
		claim = |v| all_always(rules.always, v.state).both((act.guard)(v.state, v.event))
		ran = run_find_vacuity($tracker, "guard_vacuity_action_${$idx.to_str()}", vars, claim)?
		$tracker = ran.tracker
		match ran.outcome {
			Found(v) => {
				$results = $results.append({
					action_index: $idx,
					event_sample: Sample(v.event),
					status: Satisfiable,
				})
			}
			None => {
				sample = match unit_events.get($idx) {
					Ok(Unit(u)) => Sample(u)
					_ => NoSample
				}
				$results = $results.append({
					action_index: $idx,
					event_sample: sample,
					status: Vacuous,
				})
				return Ok({ outcome: FoundVacuous($idx), results: $results, tracker: $tracker })
			}
			GaveUp(_) =>
				return Ok({ outcome: VacuityGaveUp($idx), results: $results, tracker: $tracker })
		}
		$idx = $idx + 1
	}
	Ok({ outcome: AllSatisfiable, results: $results, tracker: $tracker })
}

## Which actions can happen in `init`. An action that can is part of a run, and
## when none can there is no run to speak of. For any other action, only a
## search from `init` could tell whether it ever happens, so it is `unchecked`.
## So is one that the solver gave up on, which never counts as impossible.
first_steps : SymbolicModel.Machine(state, event), List([Unit(event), NonUnit]), Tracker -> Try({ none_possible : Bool, unchecked : List(U64), tracker : Tracker }, SymbolicModel.Problem)
first_steps = |machine, unit_events, tracker| {
	var $tracker = tracker
	var $unchecked = []
	var $none_possible = Bool.True
	var $idx = 0
	for act in machine.actions {
		can_happen = match unit_events.get($idx) {
			Ok(Unit(ev)) => match (act.guard)(machine.init, ev).eval() {
				Ok(Bool.True) => Yes
				Ok(Bool.False) => No
				Err(_) => Unknown
			}
			_ => if exhausted($tracker) {
				Unknown
			} else {
				ran = run_find($tracker, "first_step_action_${$idx.to_str()}", "symbolic_first_step", act.event, |ev| (act.guard)(machine.init, ev))?
				$tracker = ran.tracker
				match ran.outcome {
					Found(_) => Yes
					None => No
					GaveUp(_) => Unknown
				}
			}
		}
		match can_happen {
			Yes => {
				$none_possible = Bool.False
			}
			No => {
				$unchecked = $unchecked.append($idx)
			}
			Unknown => {
				$none_possible = Bool.False
				$unchecked = $unchecked.append($idx)
			}
		}
		$idx = $idx + 1
	}
	Ok({ none_possible: $none_possible, unchecked: $unchecked, tracker: $tracker })
}

## How far from `init` the solver looks for actions after a proof, and how many
## states are followed by evaluation before it is asked.
reach_depth = 4.U64

reach_states = 64.U64

## Look for a run that takes each of `wanted`. Runs are first followed by
## evaluation, which misses nothing in a machine whose events are all fixed. The
## solver is asked only about the actions this leaves over in other machines,
## and for little compared with the proof. The proof stands whatever comes of
## it, so a search that stops early only lowers `looked_within`.
look_for_actions : SymbolicModel.Machine(state, event), List([Unit(event), NonUnit]), List(SymbolicModel.ActionVacuity(event)), List(U64), List(U64), Tracker -> Try({ not_reached : List(U64), looked_within : [Steps(U64), AllSteps], tracker : Tracker }, SymbolicModel.Problem)
look_for_actions = |machine, unit_events, samples, wanted, taken, tracker| {
	followed = follow_runs(machine, unit_events, samples, wanted.drop_if(|index| taken.contains(index)))
	if followed.not_reached.is_empty() or unit_events.all(
		|one| match one {
			Unit(_) => Bool.True
			NonUnit => Bool.False
		},
	) {
		return Ok({ not_reached: followed.not_reached, looked_within: followed.looked_within, tracker })
	}

	clauses = |claims| claims.fold(0.U64, |sum, claim| sum + claim.clauses)
	proof_clauses = clauses(tracker.claims)
	var $left = followed.not_reached
	var $tracker = tracker
	var $conflicts = U64.min(tracker.remaining, 50 + tracker.effort.conflicts // 10)
	var $depth = 2.U64
	while $depth <= reach_depth and !$left.is_empty() {
		spent_clauses = clauses($tracker.claims) - proof_clauses
		if $conflicts == 0 or (spent_clauses > 1_000 and spent_clauses > proof_clauses // 10) {
			break
		}
		left = $left
		vars = Solve.several(step_choice_vars(machine.actions), $depth)
		claim = |choices| {
			var $cur = machine.init
			var $conds = []
			for choice in choices {
				$conds = $conds.append(chosen_guard(machine.actions, $cur, choice))
				# Only the guard of the last step matters.
				if $conds.len() < 2 * choices.len() - 1 {
					next = chosen_step(machine, $cur, choice)
					$conds = $conds.append(checked_successor(machine, $cur, choice, next))
					$cur = next
				}
			}
			last = choices.last() ?? crash "at least two steps"
			$conds = $conds.append(Solve.any(left.map(|index| last.tag.eq(Solve.num(index)))))
			Solve.all($conds)
		}
		certify = if ($tracker.certify == Always) Always else Off
		match run_find({ ..$tracker, remaining: $conflicts, certify }, "look_for_actions_${$depth.to_str()}", "symbolic_action_reach", vars, claim) {
			Err(InvalidProof(at)) => return Err(InvalidProof(at))
			Err(Disagreement) => return Err(Disagreement)
			Err(_) => {
				break
			}
			Ok(ran) => {
				spent = $conflicts - ran.tracker.remaining
				$conflicts = ran.tracker.remaining
				$tracker = { ..ran.tracker, remaining: $tracker.remaining - spent, certify: $tracker.certify }
				match ran.outcome {
					Found(choices) => {
						reached = choices.map(|choice| choice.tag.value())
						$left = $left.drop_if(|index| reached.contains(index))
					}
					None => {
						$depth = $depth + 1
					}
					GaveUp(_) => {
						break
					}
				}
			}
		}
	}
	Ok({ not_reached: $left, looked_within: Steps($depth - 1), tracker: $tracker })
}

## Follow the runs whose events are known: the fixed ones, and for any other
## action the sample that its guard was found to allow. `looked_within` holds only
## for a machine whose events are all fixed.
follow_runs : SymbolicModel.Machine(state, event), List([Unit(event), NonUnit]), List(SymbolicModel.ActionVacuity(event)), List(U64) -> { not_reached : List(U64), looked_within : [Steps(U64), AllSteps] }
follow_runs = |machine, unit_events, samples, wanted| {
	known = unit_events.map_with_index(
		|one, index| match (one, samples.get(index)) {
			(Unit(event), _) => Known(event)
			(NonUnit, Ok({ event_sample: Sample(event), .. })) => Known(event)
			_ => Unknown
		},
	)
	var $left = wanted
	var $looked = AllSteps
	settle = machine.state_domain.settle
	var $places = match settle(machine.init) {
		Ok(first) => [{ state: first.value, numbers: first.numbers, steps: 0.U64 }]
		Err(_) => return { not_reached: wanted, looked_within: Steps(0) }
	}
	var $at = 0
	while $at < $places.len() and !$left.is_empty() {
		place = $places.get($at) ?? crash "index within the places"
		var $index = 0
		for act in machine.actions {
			match known.get($index) {
				Ok(Known(event)) => match (act.guard)(place.state, event).eval() {
					Ok(Bool.True) => {
						index = $index
						$left = $left.drop_if(|one| one == index)
						match settle((act.step)(place.state, event)) {
							Ok({ value, numbers }) => if !$places.any(|seen| seen.numbers == numbers) {
								if $places.len() < reach_states {
									$places = $places.append({ state: value, numbers, steps: place.steps + 1 })
								} else {
									$looked = at_most($looked, place.steps + 1)
								}
							}
							Err(_) => {
								$looked = at_most($looked, place.steps + 1)
							}
						}
					}
					Ok(Bool.False) => {}
					Err(_) => {
						$looked = at_most($looked, place.steps)
					}
				}
				_ => {}
			}
			$index = $index + 1
		}
		$at = $at + 1
	}
	{ not_reached: $left, looked_within: $looked }
}

at_most : [Steps(U64), AllSteps], U64 -> [Steps(U64), AllSteps]
at_most = |looked, steps| match looked {
	AllSteps => Steps(steps)
	Steps(fewer) => Steps(U64.min(fewer, steps))
}

ordered_goal_names : SymbolicModel.SortedRules(state, event, Solve.Claim) -> List(Str)
ordered_goal_names = |rules| {
	var $names = []
	var $s_idx = 0
	var $t_idx = 0
	while $s_idx < rules.goals.len() or $t_idx < rules.step_goals.len() {
		match (rules.goals.get($s_idx), rules.step_goals.get($t_idx)) {
			(Ok(sg), Ok(tg)) if sg.id > tg.id => {
				$names = $names.append(tg.name)
				$t_idx = $t_idx + 1
			}
			(Ok(sg), _) => {
				$names = $names.append(sg.name)
				$s_idx = $s_idx + 1
			}
			(Err(_), Ok(tg)) => {
				$names = $names.append(tg.name)
				$t_idx = $t_idx + 1
			}
			(Err(_), Err(_)) => {
				break
			}
		}
	}
	$names
}

## A compact verdict has nowhere to carry the second (goal) result. Never
## discard an inconclusive or negative result explicitly requested by the caller.
require_goals : List(SymbolicModel.GoalCheck(state, event)) -> Try({}, SymbolicModel.Problem)
require_goals = |goals| {
	for goal in goals {
		match goal.verdict {
			Reached(_) => {}
			Unreached({ depth }) => return Err(UnreachedGoal({ name: goal.name, depth }))
			GaveUp({ effort, .. }) => return Err(GaveUp(effort))
			NoSuchGoal => return Err(Malformed)
		}
	}
	Ok({})
}

maybe_check_goals : SymbolicModel.Machine(state, event), [Ignore, CheckWithin(U64)], Tracker -> Try({ goals : List(SymbolicModel.GoalCheck(state, event)), taken : List(U64), tracker : Tracker }, SymbolicModel.Problem)
maybe_check_goals = |machine, check_goals, tracker| match check_goals {
	Ignore => Ok({ goals: [], taken: [], tracker })
	CheckWithin(depth) => {
		names = ordered_goal_names(machine.rules)
		if names.is_empty() {
			return Ok({ goals: [], taken: [], tracker })
		}
		var $tracker = tracker
		var $results = List.with_capacity(names.len())
		var $taken = []
		for goal_name in names {
			ran = find_goal_with_tracker(machine, goal_name, depth, $tracker)?
			$tracker = ran.tracker
			$results = $results.append({ name: goal_name, verdict: ran.verdict })
			$taken = $taken.concat(ran.taken)
		}
		Ok({ goals: $results, taken: $taken, tracker: $tracker })
	}
}

## `taken` holds the index of each action on the way to the goal.
find_goal_with_tracker : SymbolicModel.Machine(state, event), Str, U64, Tracker -> Try({ verdict : SymbolicModel.GoalVerdict(state, event), taken : List(U64), tracker : Tracker }, SymbolicModel.Problem)
find_goal_with_tracker = |machine, goal_name, depth, tracker| {
	rules = machine.rules
	target_goal = match rules.goals.find_first(|g| g.name == goal_name) {
		Ok(g) => StateGoal(g)
		Err(_) => match rules.step_goals.find_first(|g| g.name == goal_name) {
			Ok(g) => StepGoal(g)
			Err(_) => return Ok({ verdict: NoSuchGoal, taken: [], tracker })
		}
	}

	match target_goal {
		StateGoal(g) => {
			init_holds = (g.test)(machine.init).eval().map_err(map_problem)?
			if init_holds {
				return Ok({ verdict: Reached({ depth: 0, trace: [], states: [machine.init] }), taken: [], tracker })
			}
		}
		StepGoal(_) => {}
	}

	if machine.actions.is_empty() or depth == 0 {
		return Ok({ verdict: Unreached({ depth: depth }), taken: [], tracker })
	}

	var $tracker = tracker
	var $d = 1
	while $d <= depth {
		if exhausted($tracker) {
			return Ok({ verdict: GaveUp({ depth: $d, effort: $tracker.effort }), taken: [], tracker: $tracker })
		}
		vars = Solve.several(step_choice_vars(machine.actions), $d)
		claim = |choices| {
			var $cur = machine.init
			var $prev = machine.init
			var $last_choice = choices.first() ?? crash "d >= 1"
			var $conds = []
			for choice in choices {
				$conds = $conds.append(chosen_guard(machine.actions, $cur, choice))
				next = chosen_step(machine, $cur, choice)
				$conds = $conds.append(checked_successor(machine, $cur, choice, next))
				$prev = $cur
				$cur = next
				$last_choice = choice
			}
			goal_cond = match target_goal {
				StateGoal(g) => (g.test)($cur)
				StepGoal(g) => chosen_step_goal(machine.actions, g, $prev, $last_choice, $cur)
			}
			$conds = $conds.append(goal_cond)
			Solve.all($conds)
		}
		ran = run_find($tracker, "find_goal_${goal_name}_${$d.to_str()}", "symbolic_find_goal", vars, claim)?
		$tracker = ran.tracker
		match ran.outcome {
			Found(choices) => {
				rebuilt = reconstruct_trace(machine, machine.init, choices)
				return Ok({ verdict: Reached({ depth: $d, trace: rebuilt.trace, states: rebuilt.states }), taken: choices.map(|choice| choice.tag.value()), tracker: $tracker })
			}
			None => {
				$d = $d + 1
			}
			GaveUp(_) => return Ok({ verdict: GaveUp({ depth: $d, effort: $tracker.effort }), taken: [], tracker: $tracker })
		}
	}
	Ok({ verdict: Unreached({ depth: depth }), taken: [], tracker: $tracker })
}

map_problem : Solve.Problem -> SymbolicModel.Problem
map_problem = |problem| match problem {
	Overflow => Overflow
	DivByZero => DivByZero
	OutOfBounds => OutOfBounds
	WidthMismatch(w) => WidthMismatch(w)
	LiteralTooLarge(l) => LiteralTooLarge(l)
	BadWidth(w) => BadWidth(w)
	BadRange(r) => BadRange(r)
	Unbound(id) => Unbound(id)
	NoSuchExtra(id) => NoSuchExtra(id)
	UnreferencedSymbolic => UnreferencedSymbolic
	Malformed => Malformed
	GaveUp(eff) => GaveUp(eff)
	Solver(s) => Solver(s)
	InvalidProof(step) => InvalidProof(step)
	Disagreement => Disagreement
}

# -- Validation & unit-event extraction --------------------------------------

validate_machine : SymbolicModel.Machine(state, event) -> Try(List([Unit(event), NonUnit]), SymbolicModel.Problem)
validate_machine = |machine| {
	match machine.rules.unsupported.first() {
		Ok(bad) => return Err(UnsupportedRule(bad))
		Err(_) => {}
	}
	if machine.actions.len() > 256 {
		return Err(TooManyActions(machine.actions.len()))
	}
	SymbolicModel.validate_domains(machine)?
	check_rest = !machine.rules.rest.is_empty()
	var $unit_events = List.with_capacity(machine.actions.len())
	var $idx = 0
	for act in machine.actions {
		if act.is_unit {
			ev = solve_extract_pure(act.event).map_err(map_problem)?
			$unit_events = $unit_events.append(Unit(ev))
		} else {
			if check_rest {
				match act.progress_witness {
					None => return Err(ParameterizedAtRest($idx))
					Witness(_) => {}
				}
				if solve_has_bounded_decls(act.event) {
					return Err(ParameterizedBoundedEvent($idx))
				}
			}
			$unit_events = $unit_events.append(NonUnit)
		}
		$idx = $idx + 1
	}
	Ok($unit_events)
}

# -- Rule & at_rest helpers --------------------------------------------------

all_always : List(SymbolicModel.NamedRule(state, Solve.Claim)), state -> Solve.Claim
all_always = |rules, state| Solve.all(rules.map(|r| (r.test)(state)))

all_step_always : List(SymbolicModel.NamedRule(SymbolicModel.Transition(state, event), Solve.Claim)), SymbolicModel.Transition(state, event) -> Solve.Claim
all_step_always = |rules, tr| Solve.all(rules.map(|r| (r.test)(tr)))

all_rest : List(SymbolicModel.NamedRule(state, Solve.Claim)), state -> Solve.Claim
all_rest = |rules, state| Solve.all(rules.map(|r| (r.test)(state)))

## Sound over-approximation of `at_rest(s)` using unit events or Skolem `progress_witness`:
## `can_progress_i(s) = guard(s, w(s)) and !same(step(s, w(s)), s)` under-approximates
## true progress, so `!can_progress_i(s)` over-approximates true `at_rest`.
is_at_rest_claim : SymbolicModel.Machine(state, event), List([Unit(event), NonUnit]), state -> Solve.Claim
is_at_rest_claim = |machine, unit_events, state| {
	var $clauses = []
	var $idx = 0
	for act in machine.actions {
		ev = if act.is_unit {
			match unit_events.get($idx) {
				Ok(Unit(u)) => u
				_ => crash "unit event extracted during validation"
			}
		} else {
			match act.progress_witness {
				Witness(w) => w(state)
				None => crash "progress_witness validated before at_rest"
			}
		}
		after = (act.step)(state, ev)
		# A move outside the image of event cannot establish progress.
		domain = machine.event_domains.get($idx) ?? crash "one domain per action"
		enabled = (domain.member)(ev).both((act.guard)(state, ev))
		$clauses = $clauses.append(enabled.implies((machine.same)(after, state)))
		$idx = $idx + 1
	}
	Solve.all($clauses)
}

## Confirm whether candidate resting state `s*` actually has a parameterized action
## that can progress (preventing false `Stuck`/`Deadlock` from a weak Skolem witness),
## and propagate `ConfirmWitness(action_index)` if budget runs out.
confirm_at_rest : SymbolicModel.Machine(state, event), state, Tracker -> Try({ result : [ConfirmedRest, MissedWitness({ action_index : U64, missed_event : event }), ConfirmGaveUp(U64)], tracker : Tracker }, SymbolicModel.Problem)
confirm_at_rest = |machine, state, tracker| {
	var $tracker = tracker
	var $idx = 0
	for act in machine.actions {
		if !act.is_unit {
			if exhausted($tracker) {
				return Ok({ result: ConfirmGaveUp($idx), tracker: $tracker })
			}
			claim = |ev| (act.guard)(state, ev).both((machine.same)((act.step)(state, ev), state).not())
			ran = run_find($tracker, "confirm_witness_${$idx.to_str()}", "symbolic_confirm_witness", act.event, claim)?
			$tracker = ran.tracker
			match ran.outcome {
				Found(missed_event) => return Ok({ result: MissedWitness({ action_index: $idx, missed_event }), tracker: $tracker })
				None => {}
				GaveUp(_) => return Ok({ result: ConfirmGaveUp($idx), tracker: $tracker })
			}
		}
		$idx = $idx + 1
	}
	Ok({ result: ConfirmedRest, tracker: $tracker })
}

first_broken_always : List(SymbolicModel.NamedRule(state, Solve.Claim)), state -> [Fine, Broken(Str), Crashed(Str)]
first_broken_always = |rules, state| {
	for r in rules {
		match (r.test)(state).eval() {
			Ok(Bool.True) => {}
			Ok(Bool.False) => return Broken(r.name)
			Err(_) => return Crashed(r.name)
		}
	}
	Fine
}

first_broken_step : List(SymbolicModel.NamedRule(SymbolicModel.Transition(state, event), Solve.Claim)), SymbolicModel.Transition(state, event) -> [Fine, Broken(Str), Crashed(Str)]
first_broken_step = |rules, tr| {
	for r in rules {
		match (r.test)(tr).eval() {
			Ok(Bool.True) => {}
			Ok(Bool.False) => return Broken(r.name)
			Err(_) => return Crashed(r.name)
		}
	}
	Fine
}

classify_step_crash : SymbolicModel.Machine(state, event), SymbolicModel.SortedRules(state, event, Solve.Claim), SymbolicModel.Action(state, event), state, event -> [Guard, Step, Rule(Str)]
classify_step_crash = |machine, rules, act, state, event| {
	match first_broken_always(rules.always, state) {
		Crashed(name) => return Rule(name)
		_ => {}
	}
	match (act.guard)(state, event).eval() {
		Err(_) => Guard
		Ok(_) => {
			after = (act.step)(state, event)
			match (machine.same)(after, after).eval() {
				Err(_) => Step
				Ok(_) => match first_broken_always(rules.always, after) {
					Crashed(name) => Rule(name)
					_ => match first_broken_step(rules.step_always, { before: state, event, after }) {
						Crashed(name) => Rule(name)
						_ => Step
					}
				}
			}
		}
	}
}

# -- Functional unrolling & trace decoding -----------------------------------

StepChoice(event) : { tag : Solve.Uint, events : List(event) }

step_choice_vars : List(SymbolicModel.Action(state, event)) -> Solve.Vars(StepChoice(event))
step_choice_vars = |actions| {
	count = actions.len()
	tag_var = Solve.u8_in(0, count - 1)
	events_var = sequence_vars(actions.map(|a| a.event))
	{ tag: tag_var, events: events_var }.Solve
}

sequence_vars : List(Solve.Vars(a)) -> Solve.Vars(List(a))
sequence_vars = |items| {
	var $acc = solve_pure([])
	for item in items {
		$acc = Solve.map2($acc, item, |list, elem| list.append(elem))
	}
	$acc
}

chosen_guard : List(SymbolicModel.Action(state, event)), state, StepChoice(event) -> Solve.Claim
chosen_guard = |actions, state, choice| {
	var $cases = []
	var $i = 0
	for act in actions {
		ev = choice.events.get($i) ?? crash "choice.events length matches actions"
		$cases = $cases.append(choice.tag.eq(Solve.num($i)).both((act.guard)(state, ev)))
		$i = $i + 1
	}
	Solve.any($cases)
}

chosen_step : SymbolicModel.Machine(state, event), state, StepChoice(event) -> state
chosen_step = |machine, state, choice| {
	count = machine.actions.len()
	if count == 0 {
		return state
	}
	last_idx = count - 1
	last_act = machine.actions.get(last_idx) ?? crash "non-empty actions"
	last_ev = choice.events.get(last_idx) ?? crash "choice.events matches actions"
	var $result = (last_act.step)(state, last_ev)
	var $i = last_idx
	while $i > 0 {
		$i = $i - 1
		act = machine.actions.get($i) ?? crash "valid index"
		ev = choice.events.get($i) ?? crash "valid index"
		$result = (machine.choose)(choice.tag.eq(Solve.num($i)), (act.step)(state, ev), $result)
	}
	(machine.share)($result)
}

## Do not trust a user-supplied choose/share to preserve transition semantics.
## Require exact equality to the selected action and definedness of all fields,
## even those omitted by every user rule. Guarding each comparison keeps
## operations in unselected actions lazy.
checked_successor : SymbolicModel.Machine(state, event), state, StepChoice(event), state -> Solve.Claim
checked_successor = |machine, before, choice, after| {
	branches = List.map2(machine.actions, choice.events, |act, ev| (act.step)(before, ev))
	(machine.state_domain.successor)(choice.tag, branches, after)
}

chosen_step_always : List(SymbolicModel.Action(state, event)), List(SymbolicModel.NamedRule(SymbolicModel.Transition(state, event), Solve.Claim)), state, StepChoice(event), state -> Solve.Claim
chosen_step_always = |actions, step_rules, before, choice, after| {
	if step_rules.is_empty() {
		return Solve.truth(Bool.True)
	}
	var $cases = []
	var $i = 0
	for _ in actions {
		ev = choice.events.get($i) ?? crash "choice.events matches actions"
		$cases = $cases.append(choice.tag.eq(Solve.num($i)).implies(all_step_always(step_rules, { before, event: ev, after })))
		$i = $i + 1
	}
	Solve.all($cases)
}

chosen_step_goal : List(SymbolicModel.Action(state, event)), SymbolicModel.NamedRule(SymbolicModel.Transition(state, event), Solve.Claim), state, StepChoice(event), state -> Solve.Claim
chosen_step_goal = |actions, goal, before, choice, after| {
	var $cases = []
	var $i = 0
	for _ in actions {
		ev = choice.events.get($i) ?? crash "choice.events matches actions"
		$cases = $cases.append(choice.tag.eq(Solve.num($i)).both((goal.test)({ before, event: ev, after })))
		$i = $i + 1
	}
	Solve.any($cases)
}

reconstruct_trace : SymbolicModel.Machine(state, event), state, List(StepChoice(event)) -> { trace : List(event), states : List(state) }
reconstruct_trace = |machine, start, choices| {
	var $cur = start
	var $states = [start]
	var $trace = []
	for choice in choices {
		idx = choice.tag.value()
		act = machine.actions.get(idx) ?? crash "solved action tag in range"
		ev = choice.events.get(idx) ?? crash "solved event in range"
		$trace = $trace.append(ev)
		next = (act.step)($cur, ev)
		$states = $states.append(next)
		$cur = next
	}
	{ trace: $trace, states: $states }
}

blame_trace : SymbolicModel.Machine(state, event), List(state), List(event) -> Str
blame_trace = |machine, states, trace| {
	rules = machine.rules
	match states.last() {
		Ok(last_state) => if (machine.state_domain.member)(last_state).eval() == Ok(Bool.False) {
			return "state domain"
		} else match first_broken_always(rules.always, last_state) {
			Broken(name) => return name
			_ => {}
		}
		Err(_) => {}
	}
	if states.len() >= 2 and !trace.is_empty() {
		before = states.get(states.len() - 2) ?? crash "valid"
		after = states.last() ?? crash "valid"
		ev = trace.last() ?? crash "valid"
		match first_broken_step(rules.step_always, { before, event: ev, after }) {
			Broken(name) => return name
			_ => {}
		}
	}
	"symbolic choose/share"
}

# -- Shared BMC depth helpers ------------------------------------------------

ZeroResult(state, event) : [
	OkZero,
	ViolatedZero({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
	DeadlockZero({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
	CrashesZero({ depth : U64, trace : List(event), states : List(state) }),
	WeakWitnessZero({ depth : U64, action_index : U64, trace : List(event), states : List(state), missed_event : event }),
	ConfirmGaveUpZero(U64),
]

check_depth_zero : SymbolicModel.Machine(state, event), SymbolicModel.SortedRules(state, event, Solve.Claim), List([Unit(event), NonUnit]), Tracker -> Try({ result : ZeroResult(state, event), tracker : Tracker }, SymbolicModel.Problem)
check_depth_zero = |machine, rules, unit_events, tracker| {
	var $tracker = tracker
	match first_broken_always(rules.always, machine.init) {
		Broken(rule) => return Ok({ result: ViolatedZero({ depth: 0, rule, trace: [], states: [machine.init] }), tracker: $tracker })
		Crashed(_) => return Ok({ result: CrashesZero({ depth: 0, trace: [], states: [machine.init] }), tracker: $tracker })
		Fine => {}
	}
	if !rules.rest.is_empty() {
		if machine.actions.is_empty() {
			match first_broken_always(rules.rest, machine.init) {
				Broken(rule) => return Ok({ result: DeadlockZero({ depth: 0, rule, trace: [], states: [machine.init] }), tracker: $tracker })
				Crashed(_) => return Ok({ result: CrashesZero({ depth: 0, trace: [], states: [machine.init] }), tracker: $tracker })
				Fine => {}
			}
		} else {
			match is_at_rest_claim(machine, unit_events, machine.init).eval() {
				Ok(Bool.True) => match first_broken_always(rules.rest, machine.init) {
					Broken(rule) => {
						confirmed = confirm_at_rest(machine, machine.init, $tracker)?
						$tracker = confirmed.tracker
						match confirmed.result {
							ConfirmedRest =>
								return Ok({ result: DeadlockZero({ depth: 0, rule, trace: [], states: [machine.init] }), tracker: $tracker })
							MissedWitness({ action_index, missed_event }) =>
								return Ok({ result: WeakWitnessZero({ depth: 0, action_index, trace: [], states: [machine.init], missed_event }), tracker: $tracker })
							ConfirmGaveUp(action_index) =>
								return Ok({ result: ConfirmGaveUpZero(action_index), tracker: $tracker })
						}
					}
					Crashed(_) => return Ok({ result: CrashesZero({ depth: 0, trace: [], states: [machine.init] }), tracker: $tracker })
					Fine => {}
				}
				Ok(Bool.False) => {}
				Err(_) => return Ok({ result: CrashesZero({ depth: 0, trace: [], states: [machine.init] }), tracker: $tracker })
			}
		}
	}
	Ok({ result: OkZero, tracker: $tracker })
}

## The length of a longest run of at most `depth` steps that keeps the rules.
## Every start of a run is a run, so halving finds it, and one question is
## enough when a run reaches `depth`. A question the budget cuts short counts
## as no answer, so the length found may be less than the longest.
longest_run : SymbolicModel.Machine(state, event), SymbolicModel.SortedRules(state, event, Solve.Claim), U64, Tracker -> Try({ found : [NoRun, RunOf(U64), RunGaveUp], tracker : Tracker }, SymbolicModel.Problem)
longest_run = |machine, rules, depth, tracker| {
	var $tracker = tracker
	var $gave_up = Bool.False
	var $known = 0.U64
	var $beyond = depth + 1
	var $try = depth
	while $known + 1 < $beyond {
		if exhausted($tracker) {
			$gave_up = Bool.True
			break
		}
		vars = Solve.several(step_choice_vars(machine.actions), $try)
		claim = |choices| {
			var $cur = machine.init
			var $steps = []
			for choice in choices {
				$steps = $steps.append(chosen_guard(machine.actions, $cur, choice))
				next = chosen_step(machine, $cur, choice)
				$steps = $steps.append(checked_successor(machine, $cur, choice, next))
				$steps = $steps.append(all_always(rules.always, next))
				$steps = $steps.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
				$cur = next
			}
			Solve.all($steps)
		}
		ran = run_find($tracker, "bmc_run_${$try.to_str()}", "symbolic_bmc_run", vars, claim)?
		$tracker = ran.tracker
		match ran.outcome {
			Found(_) => {
				$known = $try
			}
			None => {
				$beyond = $try
			}
			GaveUp(_) => {
				$gave_up = Bool.True
				$beyond = $try
			}
		}
		$try = $known + ($beyond - $known) // 2
	}
	found = if $known > 0 {
		RunOf($known)
	} else if $gave_up {
		RunGaveUp
	} else {
		NoRun
	}
	Ok({ found, tracker: $tracker })
}

DepthResult(state, event) : [
	OkDepth,
	ViolatedDepth({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
	DeadlockDepth({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
	CrashesDepth({ depth : U64, trace : List(event), states : List(state) }),
	WeakWitnessDepth({ depth : U64, action_index : U64, trace : List(event), states : List(state), missed_event : event }),
	GaveUpDepth([Step, Rest, ConfirmWitness(U64)]),
]

bmc_at_depth : SymbolicModel.Machine(state, event), SymbolicModel.SortedRules(state, event, Solve.Claim), List([Unit(event), NonUnit]), U64, Tracker, Str -> Try({ result : DepthResult(state, event), tracker : Tracker }, SymbolicModel.Problem)
bmc_at_depth = |machine, rules, unit_events, depth, tracker, query_kind| {
	var $tracker = tracker
	if machine.actions.is_empty() {
		return Ok({ result: OkDepth, tracker: $tracker })
	}
	if exhausted($tracker) {
		return Ok({ result: GaveUpDepth(Step), tracker: $tracker })
	}
	vars = Solve.several(step_choice_vars(machine.actions), depth)
	claim = |choices| {
		var $cur = machine.init
		var $premises = []
		var $prev = machine.init
		var $last_choice = choices.first() ?? crash "depth >= 1"
		var $step_idx = 0
		for choice in choices {
			$premises = $premises.append(chosen_guard(machine.actions, $cur, choice))
			next = chosen_step(machine, $cur, choice)
			if $step_idx + 1 < depth {
				$premises = $premises.append(checked_successor(machine, $cur, choice, next))
				$premises = $premises.append(all_always(rules.always, next))
				$premises = $premises.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
			}
			$prev = $cur
			$cur = next
			$last_choice = choice
			$step_idx = $step_idx + 1
		}
		conclusion = Solve.all([
			checked_successor(machine, $prev, $last_choice, $cur),
			all_always(rules.always, $cur),
			chosen_step_always(machine.actions, rules.step_always, $prev, $last_choice, $cur),
		])
		Solve.all($premises).implies(conclusion)
	}
	ran = run_prove($tracker, "bmc_step_${depth.to_str()}", query_kind, "not_applicable", vars, claim)?
	$tracker = ran.tracker
	match ran.outcome {
		Proved => {}
		GaveUp(_) => return Ok({ result: GaveUpDepth(Step), tracker: $tracker })
		Refuted(choices) => {
			rebuilt = reconstruct_trace(machine, machine.init, choices)
			rule = blame_trace(machine, rebuilt.states, rebuilt.trace)
			return Ok({ result: ViolatedDepth({ depth, rule, trace: rebuilt.trace, states: rebuilt.states }), tracker: $tracker })
		}
		Crashes(choices) => {
			rebuilt = reconstruct_trace(machine, machine.init, choices)
			return Ok({ result: CrashesDepth({ depth, trace: rebuilt.trace, states: rebuilt.states }), tracker: $tracker })
		}
	}

	if !rules.rest.is_empty() {
		if exhausted($tracker) {
			return Ok({ result: GaveUpDepth(Rest), tracker: $tracker })
		}
		rest_claim = |choices| {
			var $cur = machine.init
			var $premises = []
			for choice in choices {
				$premises = $premises.append(chosen_guard(machine.actions, $cur, choice))
				next = chosen_step(machine, $cur, choice)
				$premises = $premises.append(checked_successor(machine, $cur, choice, next))
				$premises = $premises.append(all_always(rules.always, next))
				$premises = $premises.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
				$cur = next
			}
			$premises = $premises.append(is_at_rest_claim(machine, unit_events, $cur))
			Solve.all($premises).implies(all_rest(rules.rest, $cur))
		}
		ran_rest = run_prove($tracker, "bmc_rest_${depth.to_str()}", query_kind, "not_applicable", vars, rest_claim)?
		$tracker = ran_rest.tracker
		match ran_rest.outcome {
			Proved => {}
			GaveUp(_) => return Ok({ result: GaveUpDepth(Rest), tracker: $tracker })
			Refuted(choices) => {
				rebuilt = reconstruct_trace(machine, machine.init, choices)
				last_state = rebuilt.states.last() ?? machine.init
				rule = match first_broken_always(rules.rest, last_state) {
					Broken(name) => name
					_ => "at_rest"
				}
				confirmed = confirm_at_rest(machine, last_state, $tracker)?
				$tracker = confirmed.tracker
				match confirmed.result {
					ConfirmedRest =>
						return Ok({ result: DeadlockDepth({ depth, rule, trace: rebuilt.trace, states: rebuilt.states }), tracker: $tracker })
					MissedWitness({ action_index, missed_event }) =>
						return Ok({ result: WeakWitnessDepth({ depth, action_index, trace: rebuilt.trace, states: rebuilt.states, missed_event }), tracker: $tracker })
					ConfirmGaveUp(action_index) =>
						return Ok({ result: GaveUpDepth(ConfirmWitness(action_index)), tracker: $tracker })
				}
			}
			Crashes(choices) => {
				rebuilt = reconstruct_trace(machine, machine.init, choices)
				return Ok({ result: CrashesDepth({ depth, trace: rebuilt.trace, states: rebuilt.states }), tracker: $tracker })
			}
		}
	}

	Ok({ result: OkDepth, tracker: $tracker })
}
