app [target] { pf: platform "../../../platform/main.roc" }

import pf.Model
import pf.Solve
import pf.Star

# A model and a claim that fail. They are apart from offeredCommands.roc since
# they need no --fuzz build, which takes most of a minute for them.
broken = Bool.True

Event : [Up, Add(U64), Note(Str)]

counter : Model.Machine(U64, Event)
counter = {
	init: 0,
	enabled: |n| if (n < 5) [Up, Add(2), Note("it's \"ok\"")] else [],
	step: |n, event| match event {
		Up => n + 1
		Add(k) => n + k
		Note(_) => n
	},
	rules: [Model.always("never reaches four", |n| !broken or n != 4)],
}

search = Model.explore_exact_target({
	name: "counter; search",
	machine: counter,
	depth: 8,
	show_state: Str.inspect,
	show_event: Str.inspect,
	paired_target_name: "",
})

claim = Solve.prove_target({
	name: "say \"hi\"",
	vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
	claim: |v| if (broken) v.lo.lte(v.hi) else v.lo.lte(v.lo),
	variable_names: ["lo", "hi"],
})

target = Star.suite([search, claim])
