app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz
import star.Model
import star.Star

# Two machines that share a top-level list of rules and add the same number
# of their own, as members of one suite. A fault in the Roc compiler's
# lambda-set specialization compiles `shared` once for both, and one of the
# two machines then holds each shared rule with the test of the rule after
# it. `Model` takes every test through a `Box` to stay clear of that. Without
# it, one of `narrow` and `wide` checks "below six" with the test of "below
# eight" and accepts the six steps of the seed in `tests/targets.json`, which
# both must reject. The first member, `steady`, has no rule to break.
shared : List(Model.Rule(U64, [Up], Bool))
shared = [
	Model.always("below six", |n| n < 6),
	Model.always("below eight", |n| n < 8),
	Model.sometimes("reaches one", |n| n == 1),
	Model.sometimes("reaches two", |n| n == 2),
]

own : [Narrow, Wide] -> List(Model.Rule(U64, [Up], Bool))
own = |which| match which {
	Narrow => [Model.always("narrow: below twenty", |n| n < 20), Model.sometimes("narrow: reaches three", |n| n == 3)]
	Wide => [Model.always("wide: below thirty", |n| n < 30), Model.sometimes("wide: reaches four", |n| n == 4)]
}

counter : List(Model.Rule(U64, [Up], Bool)) -> Model.Machine(U64, [Up])
counter = |rules| { init: 0, enabled: |_| [Up], step: |n, _| n + 1, rules }

machine : [Narrow, Wide] -> Model.Machine(U64, [Up])
machine = |which| counter(shared.concat(own(which)))

## One step for each byte, so every input is a recording.
decode : List(U8) -> Try(List([Up]), Str)
decode = |bytes| Ok(bytes.map(|_| Up))

checks = {
	allows: |_, _| Ok({}),
	finished: |_| Bool.True,
}

## The seed: six steps, one more than "below six" allows.
six_steps : Fuzz.Example(List(U8))
six_steps = Fuzz.saved({ name: "six steps", revision: "1", bytes: [0, 0, 0, 0, 0, 0] })

member = |name, rules_of| Model.trace_target({ name, machine: rules_of, decode, allows: checks.allows, finished: checks.finished, examples: [six_steps] })

target = Star.suite([
	member("steady", counter([])),
	member("narrow", machine(Narrow)),
	member("wide", machine(Wide)),
])

told : Model.Machine(U64, [Up]), U64 -> Str
told = |checked, steps| match Model.check_trace(checked, checks, List.repeat(Up, steps)) {
	Accepted({ reached, .. }) => "accepted, reached ${Str.inspect(reached)}"
	Violated({ rule, at, .. }) => "${rule} at ${at.to_str()}"
	_ => "other"
}

## What both machines must say of five steps and of six.
expect told(machine(Narrow), 5) == "accepted, reached [\"reaches one\", \"reaches two\", \"narrow: reaches three\"]"
expect told(machine(Wide), 5) == "accepted, reached [\"reaches one\", \"reaches two\", \"wide: reaches four\"]"
expect told(machine(Narrow), 6) == "below six at 5"
expect told(machine(Wide), 6) == "below six at 5"
expect told(counter([]), 6) == "accepted, reached []"
