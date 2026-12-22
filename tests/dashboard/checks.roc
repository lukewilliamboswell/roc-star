app [target] { star: platform "../../platform/main.roc" }

# A suite with one known failure of every kind, beside a passing check of every
# kind. `scripts/test_dashboard.roc` records it, `tests/native/dashboard_artifact.zig`
# checks the recording, and `tests/dashboard/browser.mjs` checks what the
# dashboard shows for it. The names are part of those checks.

import star.Bench
import star.Fuzz
import star.Model
import star.Solve
import star.Star
import Engine

## Claims.
doubled = Solve.prove_target({
	name: "twice a half is no larger",
	vars: Solve.u8,
	claim: |x| ((x // 2) * 2).lte(x),
	variable_names: ["x"],
})

refuted = Solve.prove_target({
	name: "every byte is below 200",
	vars: Solve.u8,
	claim: |x| x.lt(200),
	variable_names: ["x"],
})

## The same claim about a plain byte, for the test the dashboard offers.
below_200 : U8 -> Bool
below_200 = |x| x < 200

## What that test cannot show: this passes for 200, and the claim is still
## false.
up_to_200 : U8 -> Bool
up_to_200 = |x| x <= 200

expect match Solve.prove(Solve.u8, |x| x.lte(200)) {
	Ok(Refuted(x)) => {
		byte = x.value().to_u8_wrap()
		byte > 200 and !up_to_200(byte)
	}
	_ => Bool.False
}

## Two bytes with names that a test must change: one is a reserved word, and
## the name in its place must not be the other one.
overflowed = Solve.prove_target({
	name: "two bytes add up to a byte",
	vars: { first: Solve.u8, second: Solve.u8 }.Solve,
	claim: |v| (v.first + v.second).gte(v.first),
	variable_names: ["input_2", "if"],
})

adds_up : U8, U8 -> Bool
adds_up = |a, b| a + b >= a

## One byte compared with a constant in each way, and three claims that say
## more than one such comparison. `tests/dashboard/proof.mjs` tries every byte.
byte_claim = |name, claim| Solve.prove_spec({ name, vars: Solve.u8, claim, variable_names: ["x"] })

compared = Solve.group(
	"claims that compare a byte",
	[
		byte_claim("x < 201", |x| x.lt(201)),
		byte_claim("x <= 230", |x| x.lte(230)),
		byte_claim("x > 9", |x| x.gt(9)),
		byte_claim("x >= 10", |x| x.gte(10)),
		byte_claim("x == 7", |x| x.eq(7)),
		byte_claim("x < 255", |x| x.lt(255)),
		byte_claim("x >= 0 when signed", |x| x.gte_signed(0)),
		byte_claim("x < 100 when signed", |x| x.lt_signed(100)),
		byte_claim("x > 5 and x < 200", |x| Solve.all([x.gt(5), x.lt(200)])),
		byte_claim("not x > 5", |x| x.gt(5).not()),
		Solve.prove_when_spec({ name: "x < 200 given x > 100", vars: Solve.u8, given: |x| x.gt(100), claim: |x| x.lt(200), variable_names: ["x"] }),
	],
)

truncated = Solve.group(
	"some bytes below 100",
	[
		Solve.enumerate_spec({
			name: "bytes below 100",
			vars: Solve.u8,
			claim: |x| x.lt(100),
			variable_names: ["x"],
			limit: 3,
		}),
	],
)

## A queue for one lock.
Lock : { inside : U8, waiting : U8 }

LockEvent : [Arrive(Str), Enter, Leave]

lock_rules = [
	Model.always("at most one worker holds the lock", |lock| lock.inside <= 1),
	Model.sometimes("two workers wait", |lock| lock.waiting == 2),
]

lock_step : Lock, LockEvent -> Lock
lock_step = |lock, event| match event {
	Arrive(_) => { ..lock, waiting: lock.waiting + 1 }
	Enter => { inside: lock.inside + 1, waiting: lock.waiting - 1 }
	Leave => { ..lock, inside: lock.inside - 1 }
}

lock_machine : (Lock -> Bool) -> Model.Machine(Lock, LockEvent)
lock_machine = |may_enter| {
	init: { inside: 0, waiting: 0 },
	enabled: |lock| {
		arrive = if (lock.waiting < 2) [Arrive("ann"), Arrive("bo \"b\"")] else []
		enter = if (may_enter(lock)) [Enter] else []
		leave = if (lock.inside > 0) [Leave] else []
		arrive.concat(enter).concat(leave)
	},
	step: lock_step,
	rules: lock_rules,
}

safe_lock = lock_machine(|lock| lock.waiting > 0 and lock.inside == 0)

racing_lock = lock_machine(|lock| lock.waiting > 0)

lock_fields : Lock -> List({ key : Str, value : Str })
lock_fields = |lock| [{ key: "inside", value: lock.inside.to_str() }, { key: "waiting", value: lock.waiting.to_str() }]

lock_target = |name, machine, paired| Model.explore_target({
	name,
	machine,
	options: { depth: 20, key: |lock| lock },
	show_state: Str.inspect,
	show_event: Str.inspect,
	state_fields: lock_fields,
	events: [Arrive("ann"), Arrive("bo \"b\""), Enter, Leave],
	paired_target_name: paired,
})

## A counter that breaks its rule at step ten, searched to depth six.
counter : Model.Machine(U64, [Add])
counter = {
	init: 0,
	enabled: |n| if (n < 12) [Add] else [],
	step: |n, _| n + 1,
	rules: [
		Model.always("the count stays below ten", |n| n < 10),
		Model.sometimes("the count reaches nine", |n| n == 9),
	],
}

bounded = Model.explore_target({
	name: "count to six",
	machine: counter,
	options: { depth: 6, key: |n| n },
	show_state: |n| n.to_str(),
	show_event: Str.inspect,
	events: [Add],
})

## The same machine, stopped by its state budget long before its depth.
few_states = Model.explore_target({
	name: "count four states",
	machine: counter,
	options: { depth: 100, max_states: 4, key: |n| n },
	show_state: |n| n.to_str(),
	show_event: Str.inspect,
	events: [Add],
})

lock_mutants = |name, mutants| Model.mutants_target({
	name,
	baseline: safe_lock,
	mutants,
	options: { depth: 20, key: |lock| lock },
	show_state: Str.inspect,
	show_event: Str.inspect,
})

racing_mutant = { name: "enter while held", machine: racing_lock }

## The rules say nothing about leaving, so this one is not noticed.
lingering_mutant = {
	name: "wait after leaving",
	machine: {
		..safe_lock,
		step: |lock, event| match event {
			Leave => { inside: lock.inside - 1, waiting: if (lock.waiting < 2) lock.waiting + 1 else lock.waiting }
			_ => lock_step(lock, event)
		},
	},
}

## Properties.
tidied! : List(U8) => Fuzz.Outcome
tidied! = |line| {
	once = Star.measure!("tidy", || Engine.tidy(line)).value
	if once != line {
		Star.mark!("a line changed")
	}
	if Engine.tidy(once) != once {
		crash "tidying a line twice changed it again"
	}
	Fuzz.keep
}

tidy = Fuzz.target_with!({
	name: "tidy is stable",
	examples: [
		Fuzz.example({ name: "two words", revision: "1", make: || "  one  two ".to_utf8() }),
		Fuzz.example({ name: "a long line", revision: "1", make: || List.repeat("ab ".to_utf8(), 200).join() }),
	],
	generator: Fuzz.raw_bytes,
	test!: tidied!,
	show: Str.inspect,
}).with_goals(["a line changed"])

bytes_target = |name, example, test| Fuzz.target_with!({
	name,
	examples: [Fuzz.example({ name: "seed", revision: "1", make: || example.to_utf8() })],
	generator: Fuzz.raw_bytes,
	test!: |bytes| {
		_ = test(bytes)
		Fuzz.keep
	},
	show: |bytes| Str.from_utf8_lossy(bytes),
})

parser_crash = bytes_target("the parser's crash", "LET", Engine.parse)

searched_crash = bytes_target("search finds the magic", "R", Engine.magic)

failed_contract = Fuzz.target_with!({
	name: "the wrong crash",
	examples: [Fuzz.example({ name: "no name", revision: "1", make: || "LET".to_utf8() })],
	generator: Fuzz.raw_bytes,
	test!: |_| {
		Star.expect_crash_matching!("missing_name", "expected a name", || Engine.parse("LET".to_utf8()))
		Fuzz.keep
	},
	show: |bytes| Str.from_utf8_lossy(bytes),
})

broken_budget = bytes_target("tidy within one allocation", "a b c d e f", Engine.tidy).with_budget([MaxAllocs(1)])

## A worker that enters twice without leaving. No check in the property
## notices: only the recorded events show it, to `the recorded lock` below.
recorded_steps = Fuzz.target_with!({
	name: "a worker records its steps",
	examples: [Fuzz.example({ name: "two workers", revision: "1", make: || 2.U8 })],
	generator: Fuzz.u8,
	test!: |workers| {
		for _ in List.repeat({}, (workers % 3).to_u64()) {
			Star.event!("lock step", Arrive("ann"))
			Star.event!("lock step", Enter)
		}
		Fuzz.keep
	},
	show: Str.inspect,
})

Step : { payload : Str }

recorded_lock_config : Model.TraceTarget(Lock, LockEvent, Step)
recorded_lock_config = {
	name: "the recorded lock",
	machine: safe_lock,
	needs: [("payloads", ["full"]), ("payload_encoding", ["json"])],
	decode: |{ meta: _, rows }| Model.map_rows(
		rows,
		|row| {
			step : Try(LockEvent, [InvalidJson(Str)])
			step = Json.parse(row.payload)
			step.map_err(|_| "not a lock step: ${row.payload}")
		},
	),
	allows: |_, _| Ok({}),
	finished: |_| Bool.True,
}

## Workloads.
marks : U64 -> List(U8)
marks = |size| List.repeat("#!".to_utf8(), size // 2).join()

count_marks = |line| line.count_if(|byte| byte == '#')

linear = Bench.workload({
	name: "count marks",
	cases: [2048, 4096, 8192, 16384, 32768, 65536],
	setup: marks,
	run: count_marks,
	max_growth: Linear,
})

quadratic = Bench.workload({
	name: "rescan marks",
	cases: [128, 256, 512, 1024, 2048, 4096],
	setup: marks,
	run: Engine.rescans,
	max_growth: Linear,
})

unjudged = Bench.workload({
	name: "tidy two sizes",
	cases: [1024, 4096],
	setup: marks,
	run: Engine.tidy,
	max_growth: Linear,
})

target = Star.suite([
	doubled,
	refuted,
	truncated,
	overflowed,
	compared,
	lock_target("one worker holds the lock", safe_lock, "tidy is stable"),
	lock_target("two workers race", racing_lock, ""),
	bounded,
	few_states,
	lock_mutants("rules catch a race", [racing_mutant]),
	lock_mutants("rules miss a slow leaver", [racing_mutant, lingering_mutant]),
	tidy,
	parser_crash,
	searched_crash,
	failed_contract,
	broken_budget,
	recorded_steps,
	Model.trace_target(recorded_lock_config),
	Fuzz.mutants_target({
		name: "tidy catches a parser crash",
		baseline: tidy,
		mutants: [{ name: "parse instead", target: parser_crash }],
	}),
	linear,
	quadratic,
	unjudged,
])
