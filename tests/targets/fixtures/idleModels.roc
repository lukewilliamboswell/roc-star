app [target] { star: platform "../../../platform/main.roc" }

# Models in which nothing happened, each beside a twin that is tested.
# `scripts/test_models.roc` runs every member and reads what it says.

import star.Model
import star.Solve
import star.Star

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

silent : Model.Machine(U64, Event)
silent = { ..exchange, enabled: |_| [] }

answered = Model.leads_to("a sent message is answered", |state| state == 1, |state| state == 2)

resent = Model.leads_to("a lost message is sent again", |state| state == 7, |state| state == 1)

whole : U64 -> U64
whole = |state| state

search = |name, machine, depth, events| Model.explore_target({
	name,
	machine,
	options: { depth, key: whole },
	show_state: |state| state.to_str(),
	show_event: |event| Str.inspect(event),
	events,
})

## The same for the bounded solver: a counter that stops for good at three.
counted : List(Model.SymbolicAction(Solve.Uint, Event)) -> Model.SymbolicMachine(Solve.Uint, Event)
counted = |actions| {
	vars: Solve.u8,
	init: Solve.Uint.from_u8(0),
	same: |a, b| a.eq(b),
	choose: |either, a, b| Solve.if_else(either, a, b),
	share: |state| state.shared(),
	actions,
	rules: [Model.always("at most three", |state| state.lte(3))],
}

count_up = Model.symbolic_action(Send, |state| state.lt(3), |state| state + 1)

dead = Model.symbolic_action(Ack, |state| state.lt(2).both(state.gt(5)), |state| state)

bounded = |name, machine, depth| Model.bmc_target({
	name,
	machine,
	depth,
	show_state: |state| state.value().to_str(),
	show_event: |event| Str.inspect(event),
})

## Two is allowed by the rule and never reached, so this guard holds in no run.
unreached = Model.symbolic_action(Wrap, |state| state.eq(2), |state| state)

## Leaves zero for one and stops there.
leave = Model.symbolic_action(Send, |state| state.eq(0), |_| Solve.Uint.from_u8(1))

## Each action needs the one before it: zero, one, two, three.
chain = [
	leave,
	Model.symbolic_action(Ack, |state| state.eq(1), |_| Solve.Uint.from_u8(2)),
	Model.symbolic_action(Wrap, |state| state.eq(2), |_| Solve.Uint.from_u8(3)),
]

proved = |name, actions| Model.prove_inductive_target({
	name,
	machine: counted(actions),
	show_state: |state| state.value().to_str(),
	show_event: |event| Str.inspect(event),
})

proved_by_k = |name, actions| Model.prove_k_inductive_target({
	name,
	machine: counted(actions),
	max_k: 2,
	show_state: |state| state.value().to_str(),
	show_event: |event| Str.inspect(event),
})

## Any number below `size` can come next. A walk picks each one with a byte.
pick_one : U64 -> Model.Machine(U64, U64)
pick_one = |size| {
	init: 0,
	enabled: |_| List.repeat(0, size).map_with_index(|_, index| index),
	step: |_, event| event,
	rules: [Model.always("below the size", |state| state < size)],
}

walked = |name, size| Model.walk_target({
	name,
	machine: pick_one(size),
	examples: [Model.walk_example(pick_one(size), { name: "last a byte picks", revision: "1", trace: [255] })],
})

target = Star.suite([
	search("tested", { ..exchange, rules: exchange.rules.append(answered) }, 9, [Send, Ack, Wrap]),
	search("no-step", silent, 9, [Send, Ack, Wrap]),
	search("no-depth", exchange, 0, [Send, Ack, Wrap]),
	search("no-trigger", { ..exchange, rules: exchange.rules.append(resent) }, 9, [Send, Ack, Wrap]),
	search("trigger-not-seen", { ..exchange, rules: exchange.rules.append(resent) }, 1, [Send, Ack, Wrap]),
	search("can-stop", { ..exchange, enabled: |state| if (state == 0) [Send] else if (state == 1) [Ack] else [] }, 9, []),
	Model.mutants_target({
		name: "idle-mutant",
		baseline: exchange,
		mutants: [{ name: "never enabled", machine: silent }],
		options: { depth: 9, key: whole },
		show_state: |state| state.to_str(),
		show_event: |event| Str.inspect(event),
	}),
	Model.mutants_target({
		name: "idle-baseline",
		baseline: silent,
		mutants: [{ name: "enabled", machine: exchange }],
		options: { depth: 9, key: whole },
		show_state: |state| state.to_str(),
		show_event: |event| Str.inspect(event),
	}),
	bounded("bmc-tested", counted([count_up]), 3),
	bounded("bmc-stops-early", counted([count_up]), 9),
	bounded("bmc-no-step", counted([dead]), 3),
	bounded("bmc-dead-guard", counted([count_up, dead]), 3),
	proved("proof-tested", [count_up]),
	proved("proof-no-action", []),
	proved("proof-no-step", [unreached]),
	proved("proof-unreached-guard", [leave, unreached]),
	proved("proof-chain", chain),
	proved("proof-dead-guard", [count_up, dead]),
	proved_by_k("k-proof-tested", [count_up]),
	proved_by_k("k-proof-no-action", []),
	proved_by_k("k-proof-no-step", [unreached]),
	proved_by_k("k-proof-unreached-guard", [leave, unreached]),
	proved_by_k("k-proof-chain", chain),
	proved_by_k("k-proof-dead-guard", [count_up, dead]),
	walked("walk-256", 256),
	walked("walk-257", 257),
])
