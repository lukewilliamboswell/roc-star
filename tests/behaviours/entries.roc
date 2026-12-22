app [target] { star: platform "../../platform/main.roc" }

# One pair for each function of the platform that makes a target and that the
# other programs here do not use: `good` must pass and `bad` must not. The bad
# one differs in one value, so a function that lost its check would show.

import star.Bench
import star.Fuzz
import star.Model
import star.Solve
import star.Star

always = |_| Solve.truth(Bool.True)

below_ten = |x| x.lt(10)

## Every number below 10 is below 20, and not every one is below 5.
below = |limit| |x| x.lt(limit)

pair = |name, make| [make("${name}: good", 20), make("${name}: bad", 5)]

nine = |make| [Fuzz.example({ name: "nine", revision: "1", make })]

one_byte = |byte| [Fuzz.saved({ name: "one", revision: "1", bytes: [byte, 0, 0, 0] })]

## Adds 1, or 2 when it is wrong.
adds = |limit| if (limit == 20) 1 else 2

solved = [
	pair("prove_when_target", |name, limit| Solve.prove_when_target({ name, vars: Solve.u8, given: below_ten, claim: below(limit) })),
	pair("lemmas_target", |name, limit| Solve.lemmas_target(name, Solve.start_lemma({ name: "first", vars: Solve.u8, assumes: below_ten, proves: below(limit), variable_names: ["x"] }))),
	pair("suite_target", |name, limit| Solve.suite_target({ name, claims: [Solve.prove_when_spec({ name: "claim", vars: Solve.u8, given: below_ten, claim: below(limit) })] })),
	pair("group", |name, limit| Solve.group(name, [Solve.prove_when_spec({ name: "claim", vars: Solve.u8, given: below_ten, claim: below(limit) })])),
	pair("find_target", |name, limit| Solve.find_target({ name, vars: Solve.u8, claim: |x| x.lt(limit).both(x.gt(6)), expect_mode: Satisfiable })),
	pair("ask_target", |name, limit| Solve.ask_target({ name, vars: Solve.u8, claim: below(limit), extras: |x| [x.gt(6)], query: { near: [], assuming: [0], within: Solve.default_budget }, expect_mode: Satisfiable })),
	pair("enumerate_target", |name, limit| Solve.enumerate_target({ name, vars: Solve.uint(12), claim: |x| x.times_wrap(x).times_wrap(x).eq(27), limit: 9, budget: if (limit == 20) 100_000 else 1 })),
]

compared = [
	pair("cross_check_target", |name, limit| Solve.cross_check_target({ name, vars: Solve.u8, given: always, symbolic: |x| x.plus_wrap(1), generator: Fuzz.u8, assignment: |x| [x.to_u64()], concrete: |x| x.plus_wrap(adds(limit)).to_u64(), examples: nine(|| 9.U8), show: Str.inspect })),
	pair("cross_check_signed_target", |name, limit| Solve.cross_check_signed_target({ name, vars: Solve.u8, given: always, symbolic: |x| x.plus_wrap(1), generator: Fuzz.i8, assignment: |x| [x.to_u8_wrap().to_u64()], concrete: |x| x.to_i64() + adds(limit), examples: nine(|| -9.I8), show: Str.inspect })),
	pair("cross_check_claim_target", |name, limit| Solve.cross_check_claim_target({ name, vars: Solve.u8, given: always, symbolic: below(20), generator: Fuzz.u8, assignment: |x| [x.to_u64()], concrete: |x| x.to_u64() < limit, examples: nine(|| 9.U8), show: Str.inspect })),
	pair("prove_and_check", |name, limit| Solve.prove_and_check({ name, vars: Solve.u8, given: below_ten, symbolic: |x| x + 1, claim: |_, out| out.lt(20), generator: Fuzz.u8, assignment: |x| [x.to_u64()], concrete: |x| (x + adds(limit)).to_u64(), examples: nine(|| 9.U8), show: Str.inspect })),
	pair("prove_and_check_signed", |name, limit| Solve.prove_and_check_signed({ name, vars: Solve.u8, given: below_ten, symbolic: |x| x + 1, claim: |_, out| out.lt(20), generator: Fuzz.i8, assignment: |x| [x.to_u8_wrap().to_u64()], concrete: |x| x.to_i64() + adds(limit), examples: nine(|| 9.I8), show: Str.inspect })),
	pair("prove_and_check_claim", |name, limit| Solve.prove_and_check_claim({ name, vars: Solve.u8, given: below_ten, symbolic: below(20), claim: |_, holds| holds, generator: Fuzz.u8, assignment: |x| [x.to_u64()], concrete: |x| x.to_u64() < limit, examples: nine(|| 9.U8), show: Str.inspect })),
	pair("prove_and_check_derived", |name, limit| Solve.prove_and_check_derived({ name, vars: Solve.u8, given: below_ten, symbolic: |x| x + 1, claim: |_, out| out.lt(limit), concrete: |x| (x.value() + 1) })),
]

Turn : [Up]

## Counts to `last` and stops there.
counter : U8, List(Model.Rule(U8, Turn, Bool)) -> Model.Machine(U8, Turn)
counter = |last, rules| { init: 0, enabled: |n| if (n < last) [Up] else [], step: |n, _| n + 1, rules }

stops = |at| Model.at_rest("stops", |n| n == at)

modelled = [
	pair("explore_exact_target", |name, limit| Model.explore_exact_target({ name, machine: counter(3, [stops(if (limit == 20) 3 else 4)]), depth: 9, show_state: Str.inspect, show_event: Str.inspect })),
	pair("walk_target", |name, limit| Model.walk_target({ name, machine: counter(3, [Model.always("low", |n| n.to_u64() * 6 < limit)]), examples: one_byte(0) })),
	pair("apply_target", |name, limit| Model.apply_target({ name, machine: counter(3, [Model.always("low", |n| n.to_u64() * 6 < limit)]), decode: |bytes| bytes.map(|_| Up).take_first(3), examples: one_byte(0) })),
	pair("step_target", |name, limit| Model.step_target({ name, machine: counter(3, [Model.always("low", |n| n.to_u64() * 6 < limit)]), generator: Fuzz.u8, examples: nine(|| 0.U8) })),
]

symbolic : Solve.Uint, List(Model.Rule(Solve.Uint, Turn, Solve.Claim)) -> Model.SymbolicMachine(Solve.Uint, Turn)
symbolic = |last, rules| {
	vars: Solve.u8,
	init: Solve.Uint.from_u8(0),
	same: |a, b| a.eq(b),
	choose: |c, a, b| Solve.if_else(c, a, b),
	share: |n| n.shared(),
	actions: [Model.symbolic_action(Up, |n| n.lt(last), |n| n + 1)],
	rules,
}

at_most = |limit| Model.always("low", |n| n.lte(limit))

## Three is the last state. A limit of 20 always holds and is kept by each step
## only with the guard, and a limit of 2 breaks.
proved = [
	pair("prove_inductive_target", |name, limit| Model.prove_inductive_target({ name, machine: symbolic(3, [at_most(if (limit == 20) 3 else 2)]), show_state: |_| "", show_event: Str.inspect })),
	pair("bmc_target", |name, limit| Model.bmc_target({ name, machine: symbolic(3, [at_most(if (limit == 20) 3 else 2)]), depth: 4, show_state: |_| "", show_event: Str.inspect })),
	pair("prove_k_inductive_target", |name, limit| Model.prove_k_inductive_target({ name, machine: symbolic(3, [at_most(if (limit == 20) 3 else 2)]), max_k: 2, show_state: |_| "", show_event: Str.inspect })),
	pair(
		"cross_check_walk_target",
		|name, limit| {
			machine = symbolic(3, [at_most(3)])
			Model.cross_check_walk_target({ name, concrete: counter(if (limit == 20) 3 else 4, [Model.always("low", |n| n <= 3)]), symbolic: machine, bridge: Model.unit_bridge(machine, Solve.Uint.from_u8), examples: one_byte(0) })
		},
	),
	pair(
		"cross_check_apply_target",
		|name, limit| {
			machine = symbolic(3, [at_most(3)])
			Model.cross_check_apply_target({ name, concrete: counter(if (limit == 20) 3 else 4, [Model.always("low", |n| n <= 3)]), symbolic: machine, bridge: Model.unit_bridge(machine, Solve.Uint.from_u8), decode: |bytes| bytes.map(|_| Up).take_first(3), examples: one_byte(0) })
		},
	),
]

## `Fuzz.target` asks the type for its generator.
Small := { value : U8, other : U8 }.{
	parser_for : _
	encoder_for : _

	generator_for = |_| { value: Fuzz.u8, other: Fuzz.u8 }.Fuzz
}

fuzzed = [
	pair("target", |name, limit| Fuzz.target({ name, test: |x| if (x.value.to_u64() < limit) Fuzz.keep else crash "too high", show: Str.inspect, examples: nine(|| Small.{ value: 9, other: 0 }) })),
	pair("from_bytes!", |name, limit| Fuzz.from_bytes!({ name, test!: |bytes| if (bytes.len() * 2 < limit) 0 else crash "too long", examples: one_byte(1) })),
	pair("from_bytes", |name, limit| Fuzz.from_bytes({ name, test: |bytes| if (bytes.len() * 2 < limit) 0 else crash "too long", examples: one_byte(1) })),
	pair("differential_target", |name, limit| Fuzz.differential_target({ name, generator: Fuzz.u8, sut: |x| x.to_u64() + 1, reference: |x| x.to_u64() + adds(limit), lift: |x| x, equivalent: |a, b| a == b, show: Str.inspect, examples: nine(|| 9.U8) })),
	pair("differential_target!", |name, limit| Fuzz.differential_target!({ name, generator: Fuzz.u8, sut!: |x| x.to_u64() + 1, reference!: |x| x.to_u64() + adds(limit), lift: |x| x, equivalent: |a, b| a == b, show: Str.inspect, examples: nine(|| 9.U8) })),
]

spent : U64 -> U64
spent = |n| List.repeat(n, n).fold(0, |sum, one| sum.plus_wrap(one))

checked = |n, limit| if (limit == 20) spent(n) else crash "no result"

measured = [
	pair("workload!", |name, limit| Bench.workload!({ name, cases: [64], setup!: |n| n, run!: |n| checked(n, limit) })),
	pair("in_place", |name, limit| Bench.in_place({ name, cases: [64], setup: |n| n, update: |n| checked(n, limit) })),
	pair("in_place!", |name, limit| Bench.in_place!({ name, cases: [64], setup!: |n| n, update!: |n| checked(n, limit) })),
	pair("scenario", |name, limit| Bench.scenario({ name, setup: || 64, run: |n| checked(n, limit) })),
	pair("scenario!", |name, limit| Bench.scenario!({ name, setup!: || 64, run!: |n| checked(n, limit) })),
	pair("from_model", |name, limit| Bench.from_model({ name, machine: counter(3, []), cases: [3.U64], plan: |n| { setup: [], timed: List.repeat(Up, n) }, sut_init: 0.U64, sut_step: |sum, _| sum + checked(64, limit), finish: |sum| sum })),
]

every = |groups| groups.join_map(|members| members)

target = Star.suite(every(solved).concat(every(compared)).concat(every(modelled)).concat(every(proved)).concat(every(fuzzed)).concat(every(measured)))
