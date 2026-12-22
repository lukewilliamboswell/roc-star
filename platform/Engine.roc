## From a term and its free variables to answers from the SAT solver. Internal:
## `Solve` wraps this in typed records, and the brute-force validation in
## roc-star's `tests/solve/validate` drives it with raw terms.
##
## Every set of values returned from here has been run through `Term.holds`
## first. A solver answer the evaluator rejects is reported as `Disagreement`
## instead of being passed on.
import sat.Rocsat
import Term
import Circuit
import Blast
import CnfCompile
import LratCheck
import RupCheck

Engine := [].{

	## One free variable: a number of some width within `lo..=hi`, or a truth value.
	Decl : CnfCompile.Decl

	## A claim built into the formula but not forced: the elaborated term and
	## the wire that is true when it holds. A question may assume it.
	Extra : CnfCompile.Extra

	Compiled : CnfCompile.Compiled

	## What a run of the solver cost: its own counters. They do not depend on
	## the machine or the build, so the same question always costs the same.
	Effort : { conflicts : U64, decisions : U64, propagations : U64, restarts : U64 }

	## A budget that never runs out.
	no_limit : U64
	no_limit = U64.highest

	## Elaborate the claim and build its circuit. A free variable gets one fresh
	## wire per bit its range can use; bits above the highest bit of `hi` are
	## fixed to zero, so a narrow range in a wide type costs the solver little.
	compile : List(Decl), Term -> Try(Compiled, Term.Fault)
	compile = |decls, raw| CnfCompile.compile(decls, raw)

	## `compile`, with further claims built over the same free variables for
	## questions to assume.
	compile_with : List(Decl), Term, List(Term) -> Try(Compiled, Term.Fault)
	compile_with = |decls, raw, raw_extras| CnfCompile.compile_with(decls, raw, raw_extras)

	## Compile once with operator-level clause accounting enabled.
	compile_report : List(Decl), Term, List(Term) -> Try(Compiled, Term.Fault)
	compile_report = |decls, raw, extras| CnfCompile.compile_report(decls, raw, extras)

	build : List(Decl), Term, List(Term), Circuit.Net -> Try(Compiled, Term.Fault)
	build = |decls, raw, raw_extras, initial| CnfCompile.build(decls, raw, raw_extras, initial)

	## What the solver is given: free variables, the bits it is free to
	## choose, and the solver variables and clauses of the formula (with the
	## two that state the question).
	size : Compiled -> { free_variables : U64, bits : U64, solver_variables : U64, clauses : U64 }
	size = |compiled| CnfCompile.size(compiled)

	## The wire to force for each question: values where the claim holds, or
	## values where it does not (false or crashing).
	goal : Compiled, [Holding, Failing] -> I32
	goal = |compiled, wanted| CnfCompile.goal(compiled, wanted)

	## The formula as the solver takes it: every clause in one list, each
	## ended by a zero, the last two being the ones that put the free variables in
	## range and force the question.
	clauses : Compiled, [Holding, Failing] -> List(I32)
	clauses = |compiled, wanted| CnfCompile.clauses(compiled, wanted)

	## A solver holding the formula, with the free variables in range and the
	## question forced. Every clause goes in with one call, in the form the
	## circuit already keeps them.
	load : Compiled, [Holding, Failing] -> Try(Rocsat.State, Term.Fault)
	load = |compiled, wanted| {
		sat = Rocsat.add_clauses_flat(Rocsat.new({}), clauses(compiled, wanted)) ? Solver
		Ok(sat)
	}

	## What answers are read from and checked against, once the formula is in
	## a solver.
	Asked : CnfCompile.Asked

	asked : Compiled, [Holding, Failing] -> Asked
	asked = |compiled, wanted| CnfCompile.asked(compiled, wanted)

	asked_named : Compiled, [Holding, Failing], List(Str) -> Asked
	asked_named = |compiled, wanted, extra_names| CnfCompile.asked_named(compiled, wanted, extra_names)

	## A formula compiled and loaded once, to be asked any number of times.
	## Nothing in it is a function.
	Ready : { sat : Rocsat.State, asked : Asked }

	prepare : Compiled, [Holding, Failing] -> Try(Ready, Term.Fault)
	prepare = |compiled, wanted| prepare_named(compiled, wanted, [])

	prepare_named : Compiled, [Holding, Failing], List(Str) -> Try(Ready, Term.Fault)
	prepare_named = |compiled, wanted, extra_names| {
		sat = load(compiled, wanted)?
		Ok({ sat, asked: asked_named(compiled, wanted, extra_names) })
	}

	## The proposals as literals for the solver to prefer, in the order that
	## decides between them: free variables in the order they were declared, and
	## within a number from its highest free bit down to its lowest. Each
	## literal says "this bit is as in the proposal".
	##
	## A proposal is first moved inside the free variable's range. Free
	## variables past the end of `proposed` are not listed, and neither are
	## bits the range fixes.
	preferences : List(List(I32)), List(Decl), List(U64) -> List(I32)
	preferences = |inputs, decls, proposed| CnfCompile.preferences(inputs, decls, proposed)

	## The wires of the extra claims a question assumes, by their positions.
	assumptions : List(Extra), List(U64) -> Try(List(I32), Term.Fault)
	assumptions = |extras, assumed| CnfCompile.assumptions(extras, assumed)

	## The value the solver gave each free variable.
	read : Rocsat.State, List(List(I32)) -> List(U64)
	read = |sat, inputs| inputs.map(
		|wires| {
			var $number = 0
			var $weight = 1
			for wire in wires {
				on = if wire == Circuit.yes {
					Bool.True
				} else if wire == Circuit.no {
					Bool.False
				} else {
					Rocsat.value(sat, wire) == Ok(True)
				}
				if on {
					$number = $number.bitwise_or($weight)
				}
				$weight = $weight.shl_wrap(1)
			}
			$number
		},
	)

	## Is every value inside the range its free variable was declared with?
	inside : List(Decl), List(U64) -> Bool
	inside = |decls, values| CnfCompile.inside(decls, values)

	## Signed assumption on a declared `Flag` variable.
	FlagAssumption : CnfCompile.FlagAssumption

	## Expose the SAT literal for a declared `Flag` variable.
	flag_literal : Compiled, U64 -> Try(I32, Term.Fault)
	flag_literal = |compiled, id| CnfCompile.flag_literal(compiled, id)

	flag_assumptions : List(Decl), List(List(I32)), List(FlagAssumption) -> Try(List(I32), Term.Fault)
	flag_assumptions = |decls, inputs, flags| CnfCompile.flag_assumptions(decls, inputs, flags)

	confirmed_flags : List(U64), List(FlagAssumption) -> Bool
	confirmed_flags = |values, flags| CnfCompile.confirmed_flags(values, flags)

	## Do these values answer the question, according to the evaluator? They
	## must also make every assumed extra claim hold.
	confirmed : Asked, List(U64), List(U64) -> Bool
	confirmed = |question, values, assumed| CnfCompile.confirmed(question, values, assumed)

	## What one call to the solver did, as `Effort`.
	cost : Rocsat.Counters -> Effort
	cost = |did| { conflicts: did.conflicts, decisions: did.decisions, propagations: did.propagations, restarts: did.restarts }

	add_effort : Effort, Effort -> Effort
	add_effort = |a, b| {
		conflicts: a.conflicts + b.conflicts,
		decisions: a.decisions + b.decisions,
		propagations: a.propagations + b.propagations,
		restarts: a.restarts + b.restarts,
	}

	Answer : [Values(List(U64)), Nothing, GaveUp(Effort)]

	## One run of a solver that holds the formula.
	##
	## - `proposed` steers: see `preferences`. The solver branches on those
	##   literals first and in that order, so of all the answers there are, it
	##   returns the one that agrees with the proposals on the first listed bit
	##   if any does, then among those on the second, and so on. They steer
	##   this run only: the solver keeps nothing of them.
	## - `assumed` names extra claims that must hold as well.
	## - `budget` is the number of conflicts the run may meet, and it never
	##   meets more. A run that needs fewer is the same run, with the
	##   same answer, as one with no limit.
	##
	## Returns the solver as the run left it, which keeps what it learned,
	## and what the run spent, whatever it answered. `GaveUp` carries that
	## too, and its conflicts are exactly the budget.
	run : Rocsat.State, Asked, List(U64), List(U64), U64 -> Try((Rocsat.State, Answer, Effort), Term.Fault)
	run = |sat0, question, proposed, assumed, budget| run_with_flags(sat0, question, proposed, assumed, [], budget)

	## Like `run`, also assuming signed `Flag` literals.
	run_with_flags : Rocsat.State, Asked, List(U64), List(U64), List(FlagAssumption), U64 -> Try((Rocsat.State, Answer, Effort), Term.Fault)
	run_with_flags = |sat0, question, proposed, assumed, flags, budget| {
		extra_wires = assumptions(question.extras, assumed)?
		flag_wires = flag_assumptions(question.decls, question.inputs, flags)?
		wires = extra_wires.concat(flag_wires)
		preferred = preferences(question.inputs, question.decls, proposed)
		(sat1, outcome, did) = Rocsat.solve_with(sat0, { assumptions: wires, preferred, max_conflicts: budget }) ? Solver
		spent = cost(did)
		match outcome {
			Unsat => Ok((sat1, Nothing, spent))
			Unknown => Ok((sat1, GaveUp(spent), spent))
			Sat => {
				values = read(sat1, question.inputs)
				if confirmed(question, values, assumed) and confirmed_flags(values, flags) {
					Ok((sat1, Values(values), spent))
				} else {
					Err(Disagreement)
				}
			}
		}
	}

	## Build selector `Flag` variables `sel_0 .. sel_{n-1}` and wrap `hypotheses`
	## as short-circuiting `All([Choose(Flag(sel_i), h_i, Truth(True)), ...])`.
	compile_selector_query : List(Decl), List(Term), (Term -> Term) -> Try({ compiled : Compiled, selector_ids : List(U64) }, Term.Fault)
	compile_selector_query = |user_decls, hypotheses, mk_claim| {
		base_id = user_decls.len()
		n = hypotheses.len()
		sel_decls = List.repeat({ sort: Flag, lo: 0, hi: 1 }, n)
		all_decls = user_decls.concat(sel_decls)
		var $guarded = List.with_capacity(n)
		var $selector_ids = List.with_capacity(n)
		var $i = 0
		for hyp in hypotheses {
			sid = base_id + $i
			$guarded = $guarded.append(Choose(Flag(sid), hyp, Truth(Bool.True)))
			$selector_ids = $selector_ids.append(sid)
			$i = $i + 1
		}
		premise = All($guarded)
		compiled = compile(all_decls, mk_claim(premise))?
		Ok({ compiled, selector_ids: $selector_ids })
	}

	## Incremental SAT session threading `sat1` and cumulative `Effort` across
	## repeated assumption-based queries and blocking clauses.
	Session : { sat : Rocsat.State, asked : Asked, spent : Effort }

	start_session : Compiled, [Holding, Failing], List(Str) -> Try(Session, Term.Fault)
	start_session = |compiled, wanted, extra_names| {
		sat = load(compiled, wanted)?
		Ok({ sat, asked: asked_named(compiled, wanted, extra_names), spent: { conflicts: 0, decisions: 0, propagations: 0, restarts: 0 } })
	}

	run_session : Session, { proposed : List(U64), assumed : List(U64), flags : List(FlagAssumption), budget : U64 } -> Try((Session, Answer, Effort), Term.Fault)
	run_session = |session, query| {
		(sat1, answer, once) = run_with_flags(session.sat, session.asked, query.proposed, query.assumed, query.flags, query.budget)?
		Ok(({ ..session, sat: sat1, spent: add_effort(session.spent, once) }, answer, once))
	}

	## Add a blocking clause forbidding the last satisfying model on `asked.free`.
	block_last : Rocsat.State, Asked -> Try(Rocsat.State, Term.Fault)
	block_last = |sat1, question| {
		differ = question.free.map(
			|wire| if Rocsat.value(sat1, wire) == Ok(True) {
				-wire
			} else {
				wire
			},
		)
		if differ.is_empty() {
			Ok(sat1)
		} else {
			sat2 = Rocsat.add_clause(sat1, differ) ? Solver
			Ok(sat2)
		}
	}

	block_session : Session -> Try(Session, Term.Fault)
	block_session = |session| {
		sat2 = block_last(session.sat, session.asked)?
		Ok({ ..session, sat: sat2 })
	}

	## What is known about the proof behind an answer. `TooLarge` says that
	## the proof passed a size limit before it was checked to the end: it was
	## neither accepted nor rejected. `NoProof` goes with every answer that
	## needs none.
	Certificate : [Checked(U64), TooLarge, NoProof]

	## Verify a Binary LRAT proof against flat zero-terminated clauses and map
	## a rejection by `LratCheck` into `Term.Fault.InvalidProof(step)`.
	verify_lrat : List(I32), List(U8) -> Try(U64, Term.Fault)
	verify_lrat = |flat, proof| LratCheck.verify_flat(flat, proof, LratCheck.Limits.{}).map_err(|err| InvalidProof(lrat_error_step(err)))

	## `verify_lrat`, with reaching a limit kept apart from a wrong proof.
	certificate : List(I32), Try(List(U8), [ProofTooLarge]), LratCheck.Limits -> Try(Certificate, Term.Fault)
	certificate = |flat, logged, limits| match logged {
		Err(ProofTooLarge) => Ok(TooLarge)
		Ok(proof) => match LratCheck.verify_flat(flat, proof, limits) {
			Ok(steps) => Ok(Checked(steps))
			Err(LimitExceeded(_)) => Ok(TooLarge)
			Err(FuelExhausted(_)) => Ok(TooLarge)
			Err(err) => Err(InvalidProof(lrat_error_step(err)))
		}
	}

	lrat_error_step : LratCheck.Err -> U64
	lrat_error_step = |err| match err {
		LimitExceeded(_) => 0
		FuelExhausted(step) => step
		MalformedCnf(offset) => offset
		BadTag(offset, _) => offset
		TruncatedVarint(offset) => offset
		VarintOverflow(offset) => offset
		NonCanonicalVarint(offset) => offset
		BadLiteral(step, _) => step
		BadId(step, _) => step
		BadHint(step, _) => step
		BadDelete(step, _) => step
		DuplicateClauseId(step, _) => step
		MissingHint(step, _) => step
		DeletedHint(step, _) => step
		RatUnsupported(step, _) => step
		NotRup(step) => step
		MissingEmptyClause(step) => step
		TrailingBytes(offset) => offset
	}

	## Load flat clauses into a Binary LRAT proof-logging solver, solve with
	## empty assumptions, and verify any UNSAT result via `LratCheck.verify_flat`.
	prove_certified_clauses : List(I32), List(I32), U64 -> Try(([Unsat(Certificate), Sat(Rocsat.State), Unknown(Effort)], Effort), Term.Fault)
	prove_certified_clauses = |flat, preferred, budget| {
		sat0 = Rocsat.add_clauses_flat(Rocsat.new_with_lrat_proof({}), flat) ? Solver
		(sat1, outcome, did) = Rocsat.solve_with(sat0, { assumptions: [], preferred, max_conflicts: budget }) ? Solver
		spent = cost(did)
		match outcome {
			Unsat => {
				checked = certificate(flat, Rocsat.lrat_proof_bytes(sat1), LratCheck.Limits.{})?
				Ok((Unsat(checked), spent))
			}
			Sat => Ok((Sat(sat1), spent))
			Unknown => Ok((Unknown(spent), spent))
		}
	}

	## Run with Binary LRAT proof verification enabled on UNSAT (no assumptions).
	check_certified : Compiled, [Holding, Failing], List(U64), U64 -> Try((Answer, Effort, Certificate), Term.Fault)
	check_certified = |compiled, wanted, proposed, budget| check_certified_assuming(compiled, wanted, proposed, [], budget)

	## Run with Binary LRAT proof verification enabled, inlining any `assumed`
	## extras as unit clauses into the verified CNF.
	check_certified_assuming : Compiled, [Holding, Failing], List(U64), List(U64), U64 -> Try((Answer, Effort, Certificate), Term.Fault)
	check_certified_assuming = |compiled, wanted, proposed, assumed, budget| {
		wires = assumptions(compiled.extras, assumed)?
		var $flat = clauses(compiled, wanted)
		for w in wires {
			$flat = $flat.append(w).append(0)
		}
		preferred = preferences(compiled.inputs, compiled.decls, proposed)
		(outcome, spent) = prove_certified_clauses($flat, preferred, budget)?
		match outcome {
			Unsat(checked) => Ok((Nothing, spent, checked))
			Unknown(s) => Ok((GaveUp(s), spent, NoProof))
			Sat(sat1) => {
				values = read(sat1, compiled.inputs)
				if confirmed(asked(compiled, wanted), values, assumed) {
					Ok((Values(values), spent, NoProof))
				} else {
					Err(Disagreement)
				}
			}
		}
	}

	## One answer to the question within a budget of conflicts, steered
	## towards `proposed`.
	one_within : Compiled, [Holding, Failing], List(U64), U64 -> Try(Answer, Term.Fault)
	one_within = |compiled, wanted, proposed, budget| fresh(compiled, wanted, proposed, [], budget)

	## Load the formula into a new solver and run it once: what `respond`
	## does, for a formula that was built but not loaded.
	fresh : Compiled, [Holding, Failing], List(U64), List(U64), U64 -> Try(Answer, Term.Fault)
	fresh = |compiled, wanted, proposed, assumed, budget| {
		(answer, _) = fresh_detail(compiled, wanted, proposed, assumed, budget)?
		Ok(answer)
	}

	## Keep the solver counters for each verdict, including successful answers.
	fresh_detail : Compiled, [Holding, Failing], List(U64), List(U64), U64 -> Try((Answer, Effort), Term.Fault)
	fresh_detail = |compiled, wanted, proposed, assumed, budget| {
		sat = load(compiled, wanted)?
		(_, answer, spent) = run(sat, asked(compiled, wanted), proposed, assumed, budget)?
		Ok((answer, spent))
	}

	## One answer to the question, or `Nothing` when the solver shows there is
	## none. No limit: this returns when the solver does.
	one : Compiled, [Holding, Failing], List(U64) -> Try([Values(List(U64)), Nothing], Term.Fault)
	one = |compiled, wanted, proposed| match one_within(compiled, wanted, proposed, no_limit)? {
		Values(values) => Ok(Values(values))
		Nothing => Ok(Nothing)
		GaveUp(effort) => Err(GaveUp(effort))
	}

	## One answer from a prepared formula. The formula is left as it was, so
	## the same `Ready` answers every question from the same starting point.
	respond : Ready, List(U64), List(U64), U64 -> Try(Answer, Term.Fault)
	respond = |ready, proposed, assumed, budget| {
		(_, answer, _) = run(ready.sat, ready.asked, proposed, assumed, budget)?
		Ok(answer)
	}

	## Up to `limit` different answers within a budget of conflicts for all of
	## them together. After each one a clause is added that makes some chosen
	## bit differ, and the same solver carries on. `stopped` says why the list
	## ends: `Finished` when there are no more answers, `Limit` when the cap was reached,
	## `GaveUp` when the budget ran out first.
	##
	## `blocked` holds the clauses that were added, in the form of `clauses`.
	many_within : Compiled, [Holding, Failing], U64, U64 -> Try({ found : List(List(U64)), stopped : [Finished, Limit, GaveUp(Effort)], spent : Effort, blocked : List(I32) }, Term.Fault)
	many_within = |compiled, wanted, limit, budget| {
		question = asked(compiled, wanted)
		var $sat = load(compiled, wanted)?
		var $spent = { conflicts: 0, decisions: 0, propagations: 0, restarts: 0 }
		var $found = []
		var $blocked = []
		var $stopped = if limit == 0 {
			Limit
		} else {
			Finished
		}
		var $more = limit > 0
		while $more {
			(sat1, answer, once) = run($sat, question, [], [], budget - $spent.conflicts)?
			$spent = add_effort($spent, once)
			match answer {
				Nothing => {
					$sat = sat1
					$more = Bool.False
				}
				GaveUp(_) => {
					$stopped = GaveUp($spent)
					$sat = sat1
					$more = Bool.False
				}
				Values(values) => {
					$found = $found.append(values)
					differ = question.free.map(
						|wire| if Rocsat.value(sat1, wire) == Ok(True) {
							-wire
						} else {
							wire
						},
					)
					$blocked = $blocked.concat(differ).append(0)
					if differ.is_empty() or $found.len() >= limit {
						if !differ.is_empty() {
							$stopped = Limit
						}
						$sat = sat1
						$more = Bool.False
					} else {
						$sat = Rocsat.add_clause(sat1, differ) ? Solver
					}
				}
			}
		}
		Ok({ found: $found, stopped: $stopped, spent: $spent, blocked: $blocked })
	}

	## Prove with a checked certificate that no answer is left once those that
	## `blocked` forbids are taken away: what `Finished` claims.
	certify_finished : Compiled, [Holding, Failing], List(I32), U64 -> Try((Answer, Effort, Certificate), Term.Fault)
	certify_finished = |compiled, wanted, blocked, budget| {
		(outcome, spent) = prove_certified_clauses(clauses(compiled, wanted).concat(blocked), [], budget)?
		match outcome {
			Unsat(checked) => Ok((Nothing, spent, checked))
			Unknown(s) => Ok((GaveUp(s), spent, NoProof))
			Sat(_) => Err(Disagreement)
		}
	}

	## Up to `limit` different answers, with no limit on the solver.
	many : Compiled, [Holding, Failing], U64 -> Try(List(List(U64)), Term.Fault)
	many = |compiled, wanted, limit| {
		listed = many_within(compiled, wanted, limit, no_limit)?
		match listed.stopped {
			Finished | Limit => Ok(listed.found)
			GaveUp(effort) => Err(GaveUp(effort))
		}
	}

	## What answering the question once cost, within a budget of conflicts.
	spend : Compiled, [Holding, Failing], U64 -> Try(Effort, Term.Fault)
	spend = |compiled, wanted, budget| {
		sat = load(compiled, wanted)?
		(_, answer, spent) = run(sat, asked(compiled, wanted), [], [], budget)?
		match answer {
			GaveUp(_) => Err(GaveUp(spent))
			_ => Ok(spent)
		}
	}
}

## compile_report tracks operator clause costs while emitting identical CNF clauses.
expect {
	decl = { sort: Number(8), lo: 0, hi: 255 }
	product = Arith(TimesWrap, Var(0, 8), Var(1, 8))
	claim = Compare(Eq, product, Const(7, 8))
	match (Engine.compile([decl, decl], claim), Engine.compile_report([decl, decl], claim, [])) {
		(Ok(plain), Ok(tracked)) => match tracked.net.profile {
			Tracked(profile) => {
				cost = profile.ops.get(("multiply_wrap", 8)) ?? { count: 0, clauses: 0 }
				Engine.clauses(plain, Holding) == Engine.clauses(tracked, Holding) and cost.count == 1 and cost.clauses > 0 and profile.attributed < Engine.size(tracked).clauses
			}
			Untracked => Bool.False
		}
		_ => Bool.False
	}
}

## Engine.check_certified proves and Binary LRAT-verifies UNSAT claims and confirms OutOfBounds crashes.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }, { sort: Number(8), lo: 0, hi: 255 }]
	lo = Var(0, 8)
	hi = Var(1, 8)
	mid = Arith(Plus, lo, Arith(Div, Arith(Minus, hi, lo), Const(2, 8)))
	safe = Implies(Compare(Lte, lo, hi), All([Compare(Lte, lo, mid), Compare(Lte, mid, hi)]))
	oob = Compare(Eq, Select([Const(1, 8), Const(1, 8)], Var(0, 8)), Const(1, 8))
	match (Engine.compile(decls, safe), Engine.compile([decls.get(0) ?? { sort: Number(8), lo: 0, hi: 255 }], oob)) {
		(Ok(c_safe), Ok(c_oob)) => match (Engine.check_certified(c_safe, Failing, [], Engine.no_limit), Engine.one(c_oob, Failing, [])) {
			(Ok((Nothing, _, Checked(steps))), Ok(Values([v]))) => steps > 0 and v >= 2
			_ => Bool.False
		}
		_ => Bool.False
	}
}

## Engine.verify_lrat accepts valid Binary LRAT proofs and maps failures to InvalidProof(step).
expect {
	cnf = [1, 2, 0, 1, -2, 0, -1, 2, 0, -1, -2, 0]
	proof = [
		0x61,
		0x0A,
		0x02,
		0x00,
		0x02,
		0x04,
		0x00,
		0x64,
		0x02,
		0x04,
		0x00,
		0x61,
		0x0C,
		0x00,
		0x0A,
		0x06,
		0x08,
		0x00,
	]
	tampered = [
		0x61,
		0x0A,
		0x02,
		0x00,
		0x02,
		0x04,
		0x00,
		0x64,
		0x02,
		0x04,
		0x00,
		0x61,
		0x0C,
		0x00,
		0x02,
		0x06,
		0x08,
		0x00,
	]
	Engine.verify_lrat(cnf, proof) == Ok(2)
		and Engine.verify_lrat(cnf, tampered) == Err(InvalidProof(2))
}

## A proof past a size limit is `TooLarge`, neither accepted nor called wrong.
## A wrong proof within the limits is still `InvalidProof`.
expect {
	cnf = [1, 2, 0, 1, -2, 0, -1, 2, 0, -1, -2, 0]
	match Rocsat.add_clauses_flat(Rocsat.new_with_lrat_proof({}), cnf) {
		Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
			Ok((sat1, Unsat, _)) => {
				logged = Rocsat.lrat_proof_bytes(sat1)
				roomy = LratCheck.Limits.{}
				accepted = match Engine.certificate(cnf, logged, roomy) {
					Ok(Checked(steps)) => steps > 0
					_ => Bool.False
				}
				broken = match Engine.certificate(cnf, Ok([0x61]), roomy) {
					Err(InvalidProof(_)) => Bool.True
					_ => Bool.False
				}
				accepted
					and broken
					and Engine.certificate(cnf, logged, LratCheck.Limits.{ max_proof_bytes: 1 }) == Ok(TooLarge)
					and Engine.certificate(cnf, logged, LratCheck.Limits.{ step_fuel: 1 }) == Ok(TooLarge)
					and Engine.certificate(cnf, Err(ProofTooLarge), roomy) == Ok(TooLarge)
			}
			_ => Bool.False
		}
		Err(_) => Bool.False
	}
}

## Real `Rocsat.new_with_proof` round-trip over a bit-blasted `Blast.holds` claim.
expect {
	lo = Var(0, 8)
	hi = Var(1, 8)
	mid = Arith(Plus, lo, Arith(Div, Arith(Minus, hi, lo), Const(2, 8)))
	claim = Implies(Compare(Lte, lo, hi), All([Compare(Lte, lo, mid), Compare(Lte, mid, hi)]))
	net0 = Circuit.new({})
	(net1, w_lo) = Circuit.input(net0, 8)
	(net2, w_hi) = Circuit.input(net1, 8)
	match Term.elaborate(claim) {
		Ok(elab) => match Blast.holds(net2, [w_lo, w_hi], elab) {
			Ok((net3, holds)) => {
				flat = net3.clauses.append(-holds).append(0)
				match Rocsat.add_clauses_flat(Rocsat.new_with_proof({}), flat) {
					Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
						Ok((sat1, Unsat, _)) => match RupCheck.verify(flat, Rocsat.proof_bytes(sat1)) {
							Ok(steps) => steps > 0
							Err(_) => Bool.False
						}
						_ => Bool.False
					}
					Err(_) => Bool.False
				}
			}
			Err(_) => Bool.False
		}
		Err(_) => Bool.False
	}
}

## Real `Rocsat.new_with_proof` zero-conflict level-0 UNSAT `"0\n"` and 0-conflict
## bit-blasted UNSAT round-trips.
expect {
	empty_flat = [0]
	empty_ok = match Rocsat.add_clauses_flat(Rocsat.new_with_proof({}), empty_flat) {
		Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
			Ok((sat1, Unsat, spent)) => {
				proof = Rocsat.proof_bytes(sat1)
				spent.conflicts == 0 and proof == "0\n".to_utf8() and RupCheck.verify(empty_flat, proof) == Ok(1)
			}
			_ => Bool.False
		}
		Err(_) => Bool.False
	}
	net0 = Circuit.new({})
	(net1, w_x) = Circuit.input(net0, 8)
	claim = Compare(Lt, Var(0, 8), Var(0, 8))
	blast_ok = match Blast.holds(net1, [w_x], claim) {
		Ok((net2, holds)) => {
			flat = net2.clauses.append(holds).append(0)
			match Rocsat.add_clauses_flat(Rocsat.new_with_proof({}), flat) {
				Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
					Ok((sat1, Unsat, spent)) => match RupCheck.verify(flat, Rocsat.proof_bytes(sat1)) {
						Ok(steps) => spent.conflicts == 0 and steps > 0
						Err(_) => Bool.False
					}
					_ => Bool.False
				}
				Err(_) => Bool.False
			}
		}
		Err(_) => Bool.False
	}
	empty_ok and blast_ok
}

## Real multi-hundred-conflict 5-bit `TimesWrap` commutativity DRUP proof (with deletions).
expect {
	net0 = Circuit.new({})
	(net1, wa) = Circuit.input(net0, 5)
	(net2, wb) = Circuit.input(net1, 5)
	a = Var(0, 5)
	b = Var(1, 5)
	claim = Compare(Eq, Arith(TimesWrap, a, b), Arith(TimesWrap, b, a))
	match Blast.holds(net2, [wa, wb], claim) {
		Ok((net3, holds)) => {
			flat = net3.clauses.append(-holds).append(0)
			match Rocsat.add_clauses_flat(Rocsat.new_with_proof({}), flat) {
				Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
					Ok((sat1, Unsat, spent)) => match RupCheck.verify_drup(flat, Rocsat.proof_bytes(sat1)) {
						Ok(steps) => spent.conflicts > 100 and steps > 100
						Err(_) => Bool.False
					}
					_ => Bool.False
				}
				Err(_) => Bool.False
			}
		}
		Err(_) => Bool.False
	}
}

## compile_selector_query and signed FlagAssumptions preserve crash-sound short-circuiting.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }, { sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	y = Var(1, 8)
	h0 = Not(Compare(Eq, y, Const(0, 8)))
	h1 = Compare(Eq, Arith(Div, x, y), Const(1, 8))
	claim = Compare(Lte, y, x)
	match Engine.compile_selector_query(decls, [h0, h1], |premise| Implies(premise, claim)) {
		Ok({ compiled, selector_ids }) => match (selector_ids, Engine.start_session(compiled, Failing, ["h0", "h1"])) {
			([s0, s1], Ok(sess0)) => {
				both_on = Engine.run_session(sess0, { proposed: [], assumed: [], flags: [{ id: s0, polarity: Bool.True }, { id: s1, polarity: Bool.True }], budget: 10_000 })
				match both_on {
					Ok((sess1, Nothing, _)) => {
						guard_dropped = Engine.run_session(sess1, { proposed: [], assumed: [], flags: [{ id: s0, polarity: Bool.False }, { id: s1, polarity: Bool.True }], budget: 10_000 })
						match guard_dropped {
							Ok((_, Values(vals), _)) => vals.get(1) == Ok(0) and vals.get(2) == Ok(0) and vals.get(3) == Ok(1)
							_ => Bool.False
						}
					}
					_ => Bool.False
				}
			}
			_ => Bool.False
		}
		Err(_) => Bool.False
	}
}

## Session and block_session enumerate distinct models and prepare_named preserves extra_names.
expect {
	decls = [{ sort: Number(2), lo: 0, hi: 3 }]
	x = Var(0, 2)
	match Engine.compile_with(decls, Compare(Lt, x, Const(2, 2)), [Compare(Eq, x, Const(1, 2))]) {
		Ok(compiled) => match (Engine.prepare_named(compiled, Holding, ["x == 1"]), Engine.start_session(compiled, Holding, ["x == 1"])) {
			(Ok(ready), Ok(sess0)) =>
				match Engine.run_session(sess0, { proposed: [], assumed: [], flags: [], budget: 1000 }) {
					Ok((sess1, Values([v1]), _)) => match Engine.block_session(sess1) {
						Ok(sess2) => match Engine.run_session(sess2, { proposed: [], assumed: [], flags: [], budget: 1000 }) {
							Ok((sess3, Values([v2]), _)) => match Engine.block_session(sess3) {
								Ok(sess4) => match Engine.run_session(sess4, { proposed: [], assumed: [], flags: [], budget: 1000 }) {
									Ok((_, Nothing, _)) => v1 != v2 and v1 < 2 and v2 < 2 and ready.asked.extra_names == ["x == 1"]
									_ => Bool.False
								}
								Err(_) => Bool.False
							}
							_ => Bool.False
						}
						Err(_) => Bool.False
					}
					_ => Bool.False
				}
			_ => Bool.False
		}
		Err(_) => Bool.False
	}
}

# Exhaustive solver-vs-evaluator checks for Select, SelectOr, Update, ShiftBy,
# Bits, Concat, BitCount, and SignedDiv.
check_exhaustive : List(Engine.Decl), Term -> Bool
check_exhaustive = |decls, raw| {
	total = decls.fold(1, |acc, d| acc * (d.hi - d.lo + 1))
	match (Engine.compile(decls, raw), Engine.compile(decls, Not(raw))) {
		(Ok(pos), Ok(neg)) =>
			match (Engine.many(pos, Holding, total + 1), Engine.many(pos, Failing, total + 1), Engine.many(neg, Holding, total + 1)) {
				(Ok(h), Ok(f), Ok(r)) =>
					h.len() + f.len() == total and r.len() <= f.len()
				_ => Bool.False
			}
		_ => Bool.False
	}
}

## Select, SelectOr, and Update match the evaluator across narrow, wide, and crashing tables.
expect {
	d_sel_2 = [{ sort: Number(2), lo: 0, hi: 3 }, { sort: Number(3), lo: 0, hi: 7 }, { sort: Number(3), lo: 0, hi: 7 }]
	d_sel_3 = [{ sort: Number(3), lo: 0, hi: 7 }, { sort: Number(3), lo: 0, hi: 7 }, { sort: Number(3), lo: 0, hi: 7 }]
	idx2 = Var(0, 2)
	idx3 = Var(0, 3)
	v1 = Var(1, 3)
	v2 = Var(2, 3)
	crash_div = Arith(Div, v1, v2)
	sel_narrow_4 = Compare(Eq, Select([v1, crash_div, Arith(PlusWrap, v1, Const(1, 3)), Const(7, 3)], idx2), v2)
	sel_narrow_3 = Compare(Eq, Select([Const(1, 3), crash_div, v1], idx2), v2)
	sel_wide_3 = Compare(Eq, Select([Const(1, 3), crash_div, v1], idx3), v2)
	sel_or_3 = Compare(Eq, SelectOr([v1, crash_div, Const(5, 3)], idx3, Arith(Plus, v1, Const(1, 3))), v2)
	sel_or_empty = Compare(Eq, SelectOr([], Arith(Div, Const(1, 2), idx2), v1), v2)
	upd0 = Term.update([Const(1, 3), crash_div, Const(5, 3)], idx3, v1)
	upd_check_0 = Compare(Eq, upd0.get(0) ?? Const(0, 3), v2)
	upd1 = Term.update(upd0, Const(2, 2), Const(6, 3))
	upd_seq = Compare(Eq, Select(upd1, idx3), v2)
	check_exhaustive(d_sel_2, sel_narrow_4)
		and check_exhaustive(d_sel_2, sel_narrow_3)
		and check_exhaustive(d_sel_3, sel_wide_3)
		and check_exhaustive(d_sel_3, sel_or_3)
		and check_exhaustive(d_sel_2, sel_or_empty)
		and check_exhaustive(d_sel_3, upd_check_0)
		and check_exhaustive(d_sel_3, upd_seq)
}

## ShiftBy matches the evaluator for power-of-two and non-power-of-two widths.
expect {
	d_sh4_2 = [{ sort: Number(4), lo: 0, hi: 15 }, { sort: Number(2), lo: 0, hi: 3 }, { sort: Number(4), lo: 0, hi: 15 }]
	d_sh3_4 = [{ sort: Number(3), lo: 0, hi: 7 }, { sort: Number(4), lo: 0, hi: 15 }, { sort: Number(3), lo: 0, hi: 7 }]
	d_sh5_2 = [{ sort: Number(5), lo: 0, hi: 31 }, { sort: Number(2), lo: 0, hi: 3 }]
	sh4_ok = [Left, Right, RotateLeft, RotateRight].all(|dir| check_exhaustive(d_sh4_2, Compare(Eq, ShiftBy(dir, Var(0, 4), Var(1, 2)), Var(2, 4))))
	sh3_ok = [Left, Right, RotateLeft, RotateRight].all(|dir| check_exhaustive(d_sh3_4, Compare(Eq, ShiftBy(dir, Var(0, 3), Var(1, 4)), Var(2, 3))))
	sh5_ok = [Left, Right, RotateLeft, RotateRight].all(|dir| check_exhaustive(d_sh5_2, Compare(Eq, ShiftBy(dir, Var(0, 5), Var(1, 2)), Const(5, 5))))
	sh4_ok and sh3_ok and sh5_ok
}

## Bits/Concat round-trip and BitCount primitives match the evaluator exhaustively.
expect {
	roundtrip_claim = Compare(Eq, Concat(Bits(Var(0, 8), 4, 8), Bits(Var(0, 8), 0, 4)), Var(0, 8))
	roundtrip_ok = match Engine.compile([{ sort: Number(8), lo: 0, hi: 255 }], roundtrip_claim) {
		Ok(c) => Engine.one(c, Failing, []) == Ok(Nothing)
		Err(_) => Bool.False
	}
	bc_ok = [1, 2, 3, 4].all(
		|w| {
			dw = [{ sort: Number(w), lo: 0, hi: Term.mask(w) }, { sort: Number(w), lo: 0, hi: Term.mask(w) }]
			[Clz, Ctz, Popcount].all(|op| check_exhaustive(dw, Compare(Eq, BitCount(op, Var(0, w)), Var(1, w))))
		},
	)
	roundtrip_ok and bc_ok
}

## SignedDiv quotient and remainder match the evaluator across widths 1 to 3.
expect [1, 2, 3].all(
	|w| {
		dw = [{ sort: Number(w), lo: 0, hi: Term.mask(w) }, { sort: Number(w), lo: 0, hi: Term.mask(w) }, { sort: Number(w), lo: 0, hi: Term.mask(w) }]
		[Div, Rem].all(|op| check_exhaustive(dw, Compare(Eq, SignedDiv(op, Var(0, w), Var(1, w)), Var(2, w))))
	},
)

## Wide 64-bit Select indices and symmetric constant multiplications compile consistently.
expect {
	wide_sel_ok = match Engine.compile([{ sort: Number(64), lo: 0, hi: 10 }], Compare(Eq, Select([Const(5, 8), Const(6, 8), Const(7, 8)], Var(0, 64)), Const(5, 8))) {
		Ok(c) => match Engine.one(c, Failing, []) {
			Ok(Values([v])) => v >= 1 and v <= 10
			_ => Bool.False
		}
		Err(_) => Bool.False
	}
	mul_64_ok = match (
		Engine.compile([{ sort: Number(64), lo: 0, hi: 0xffff }], Compare(Eq, Arith(TimesWrap, Const(12, 64), Var(0, 64)), Const(144, 64))),
		Engine.compile([{ sort: Number(64), lo: 0, hi: 0xffff }], Compare(Eq, Arith(TimesWrap, Var(0, 64), Const(12, 64)), Const(144, 64))),
	) {
		(Ok(c1), Ok(c2)) => Engine.size(c1).clauses == Engine.size(c2).clauses and Engine.one(c1, Holding, []) == Ok(Values([12]))
		_ => Bool.False
	}
	wide_sel_ok and mul_64_ok
}
