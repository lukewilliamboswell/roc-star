## Pure CNF compilation and answer confirmation for `Engine`. Contains zero
## solver dependencies so verification roots such as `platform/checker.roc`
## can compile claims and check models without importing `sat.Rocsat`.
import Term
import Circuit
import Blast

CnfCompile := [].{

	## One free variable: a number of some width within `lo..=hi`, or a truth value.
	Decl : { sort : [Number(U8), Flag], lo : U64, hi : U64 }

	## A claim built into the formula but not forced: the elaborated term and
	## the wire that is true when it holds. A question may assume it.
	Extra : { term : Term, holds : I32 }

	Compiled : {
		net : Circuit.Net,

		## The wires of each free variable, by position, low bit first.
		inputs : List(List(I32)),

		## Every wire the solver is free to choose.
		free : List(I32),
		decls : List(Decl),

		## The elaborated claim.
		term : Term,

		## True when every free variable is inside its declared range.
		domain : I32,

		## True when the claim holds.
		holds : I32,
		extras : List(Extra),
	}

	## Elaborate the claim and build its circuit. A free variable gets one fresh
	## wire per bit its range can use; bits above the highest bit of `hi` are
	## fixed to zero, so a narrow range in a wide type costs the solver little.
	compile : List(Decl), Term -> Try(Compiled, Term.Fault)
	compile = |decls, raw| compile_with(decls, raw, [])

	## `compile`, with further claims built over the same free variables for
	## questions to assume.
	compile_with : List(Decl), Term, List(Term) -> Try(Compiled, Term.Fault)
	compile_with = |decls, raw, raw_extras| build(decls, raw, raw_extras, Circuit.new({}))

	## Compile once with operator-level clause accounting enabled.
	compile_report : List(Decl), Term, List(Term) -> Try(Compiled, Term.Fault)
	compile_report = |decls, raw, extras| build(decls, raw, extras, { ..Circuit.new({}), profile: Tracked({ attributed: 0, ops: Dict.empty() }) })

	build : List(Decl), Term, List(Term), Circuit.Net -> Try(Compiled, Term.Fault)
	build = |decls, raw, raw_extras, initial| {
		term = Term.elaborate(raw)?
		var $net = initial
		var $inputs = List.with_capacity(decls.len())
		var $free = []
		var $domain = Circuit.yes
		for decl in decls {
			match decl.sort {
				Flag => {
					(net1, wire) = Circuit.fresh($net)
					$net = net1
					$inputs = $inputs.append([wire])
					$free = $free.append(wire)
				}
				Number(width) => {
					Term.good_width(width)?
					if decl.lo > decl.hi or decl.hi > Term.mask(width) {
						return Err(BadRange({ lo: decl.lo, hi: decl.hi, width }))
					}
					wide = width.to_u64()
					used = 64 - decl.hi.count_leading_zero_bits().to_u64()
					(net1, low) = Circuit.input($net, used)
					wires = low.concat(List.repeat(Circuit.no, wide - used))
					(net2, under) = Circuit.less(net1, wires, Circuit.constant(decl.lo, wide))
					(net3, over) = Circuit.less(net2, Circuit.constant(decl.hi, wide), wires)
					(net4, within) = Circuit.and_gate(net3, -under, -over)
					(net5, domain) = Circuit.and_gate(net4, $domain, within)
					$net = net5
					$domain = domain
					$inputs = $inputs.append(wires)
					$free = $free.concat(low)
				}
			}
		}
		(net9, holds) = Blast.holds($net, $inputs, term)?
		$net = net9
		var $extras = List.with_capacity(raw_extras.len())
		for raw_extra in raw_extras {
			extra = Term.elaborate(raw_extra)?
			(next, wire) = Blast.holds($net, $inputs, extra)?
			$net = next
			$extras = $extras.append({ term: extra, holds: wire })
		}
		Ok({ net: $net, inputs: $inputs, free: $free, decls, term, domain: $domain, holds, extras: $extras })
	}

	## What the solver is given: free variables, the bits it is free to
	## choose, and the solver variables and clauses of the formula (with the
	## two that state the question).
	size : Compiled -> { free_variables : U64, bits : U64, solver_variables : U64, clauses : U64 }
	size = |compiled| {
		free_variables: compiled.decls.len(),
		bits: compiled.free.len(),
		solver_variables: Circuit.variables(compiled.net),
		clauses: compiled.net.count + 2,
	}

	## The wire to force for each question: values where the claim holds, or
	## values where it does not (false or crashing).
	goal : Compiled, [Holding, Failing] -> I32
	goal = |compiled, wanted| match wanted {
		Holding => compiled.holds
		Failing => -compiled.holds
	}

	## The formula as the solver takes it: every clause in one list, each
	## ended by a zero, the last two being the ones that put the free variables in
	## range and force the question.
	clauses : Compiled, [Holding, Failing] -> List(I32)
	clauses = |compiled, wanted| compiled.net.clauses.append(compiled.domain).append(0).append(goal(compiled, wanted)).append(0)

	## What answers are read from and checked against, once the formula is in
	## a solver.
	Asked : {
		inputs : List(List(I32)),
		free : List(I32),
		decls : List(Decl),
		term : Term,
		wanted : [Holding, Failing],
		extras : List(Extra),
		extra_names : List(Str),
	}

	asked : Compiled, [Holding, Failing] -> Asked
	asked = |compiled, wanted| asked_named(compiled, wanted, [])

	asked_named : Compiled, [Holding, Failing], List(Str) -> Asked
	asked_named = |compiled, wanted, extra_names| {
		inputs: compiled.inputs,
		free: compiled.free,
		decls: compiled.decls,
		term: compiled.term,
		wanted,
		extras: compiled.extras,
		extra_names,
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
	preferences = |inputs, decls, proposed| {
		var $lits = []
		var $id = 0
		for decl in decls {
			match proposed.get($id) {
				Ok(proposal) => {
					nearest = U64.max(decl.lo, U64.min(decl.hi, proposal))
					wires = match inputs.get($id) {
						Ok(found) => found
						Err(_) => crash "CnfCompile.preferences: input index out of bounds"
					}
					var $place = wires.len()
					while $place > 0 {
						$place = $place - 1
						wire = match wires.get($place) {
							Ok(found) => found
							Err(_) => crash "CnfCompile.preferences: wire index out of bounds"
						}
						if wire != Circuit.no and wire != Circuit.yes {
							set = nearest.shr_wrap($place.to_u8_wrap()).bitwise_and(1) == 1
							$lits = $lits.append(if (set) wire else -wire)
						}
					}
				}
				Err(_) => {}
			}
			$id = $id + 1
		}
		$lits
	}

	## The wires of the extra claims a question assumes, by their positions.
	assumptions : List(Extra), List(U64) -> Try(List(I32), Term.Fault)
	assumptions = |extras, assumed| {
		var $wires = List.with_capacity(assumed.len())
		for index in assumed {
			match extras.get(index) {
				Ok(extra) => {
					$wires = $wires.append(extra.holds)
				}
				Err(_) => {
					return Err(NoSuchExtra(index))
				}
			}
		}
		Ok($wires)
	}

	## Is every value inside the range its free variable was declared with?
	inside : List(Decl), List(U64) -> Bool
	inside = |decls, values| {
		if decls.len() != values.len() {
			return Bool.False
		}
		var $ok = Bool.True
		var $id = 0
		for decl in decls {
			# Differential checks call inside before building a SAT instance.
			# Reject malformed domains here too, even for unused variables.
			match decl.sort {
				Flag => if decl.lo != 0 or decl.hi != 1 {
					return Bool.False
				}
				Number(width) => if width == 0 or width > 64 or decl.hi > Term.mask(width) {
					return Bool.False
				}
			}
			number = match values.get($id) {
				Ok(found) => found
				Err(_) => crash "CnfCompile.inside: value index out of bounds"
			}
			if number < decl.lo or number > decl.hi {
				$ok = Bool.False
			}
			$id = $id + 1
		}
		$ok
	}

	## Signed assumption on a declared `Flag` variable.
	FlagAssumption : { id : U64, polarity : Bool }

	## Expose the SAT literal for a declared `Flag` variable.
	flag_literal : Compiled, U64 -> Try(I32, Term.Fault)
	flag_literal = |compiled, id| match compiled.decls.get(id) {
		Ok(decl) => match decl.sort {
			Flag => Blast.flag_wire(compiled.inputs, id)
			Number(_) => Err(Malformed)
		}
		Err(_) => Err(Unbound(id))
	}

	flag_assumptions : List(Decl), List(List(I32)), List(FlagAssumption) -> Try(List(I32), Term.Fault)
	flag_assumptions = |decls, inputs, flags| {
		var $wires = List.with_capacity(flags.len())
		for { id, polarity } in flags {
			match decls.get(id) {
				Ok(decl) => match decl.sort {
					Flag => {
						wire = Blast.flag_wire(inputs, id)?
						$wires = $wires.append(
							if polarity {
								wire
							} else {
								-wire
							},
						)
					}
					Number(_) => return Err(Malformed)
				}
				Err(_) => return Err(Unbound(id))
			}
		}
		Ok($wires)
	}

	confirmed_flags : List(U64), List(FlagAssumption) -> Bool
	confirmed_flags = |values, flags| flags.all(
		|{ id, polarity }| {
			expected = if polarity {
				1
			} else {
				0
			}
			match values.get(id) {
				Ok(actual) => actual == expected
				Err(_) => Bool.False
			}
		},
	)

	## Do these values answer the question, according to the evaluator? They
	## must also make every assumed extra claim hold.
	confirmed : Asked, List(U64), List(U64) -> Bool
	confirmed = |question, values, assumed| inside(question.decls, values) and (
		match (question.wanted, Term.holds(question.term, values)) {
			(Holding, Ok(held)) => held
			(Failing, Ok(held)) => !held
			(Failing, Err(Overflow)) => Bool.True
			(Failing, Err(DivByZero)) => Bool.True
			(Failing, Err(OutOfBounds)) => Bool.True
			_ => Bool.False
		}
	) and assumed.all(
		|index| match question.extras.get(index) {
			Ok(extra) => Term.holds(extra.term, values) == Ok(Bool.True)
			Err(_) => Bool.False
		},
	)
}
