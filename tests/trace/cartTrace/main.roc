app [target] { star: platform "../../../platform/main.roc" }

# An app's recorded actions, run through the app's own `update` function and
# checked against rules about the app's own state.
#
#     roc test main.roc
#     roc build --fuzz main.roc --output=cart
#     ./cart validate capture.sqlite --query-file=queries/actions.sql
#     ./cart replay recordings/accepted.recording
#     ./cart show recordings/early-ship.recording
#
# `Cart.roc` is the app's code and imports no platform. `queries/actions.sql`
# selects a recording's rows, and each file under `recordings/` is one run as
# `validate` saved it. `show` prints one.
#
# This app's platform stores an action in `payload` as JSON text, so `decode`
# reads it with the builtin `Json`. Another platform's choice needs another
# reader there, and nothing else changes.

import star.Fuzz
import star.Model
import Cart
import "recordings/accepted.recording" as accepted : List(U8)
import "recordings/early-ship.recording" as early_ship : List(U8)
import "recordings/newer-build.recording" as newer_build : List(U8)
import "recordings/no-end.recording" as no_end : List(U8)
import "recordings/lost-record.recording" as lost_record : List(U8)
import "recordings/hashed.recording" as hashed : List(U8)

rules : List(Model.Rule(Cart.Order, Cart.Action, Bool))
rules = [
	Model.step_always("an order is shipped only after it is paid", |{ before, event: _, after }| after.status != Shipped or before.status == Paid or before.status == Shipped),
	Model.step_always(
		"a payment never raises what is owed",
		|{ before, event: _, after }| match (before.status, after.status) {
			(Due(owed), Due(left)) => left <= owed
			_ => Bool.True
		},
	),
	Model.always("an order past checkout has a line", |order| order.status == Open or !order.lines.is_empty()),
	Model.sometimes("an order ships", |order| order.status == Shipped),
	Model.step_sometimes(
		"a payment falls short",
		|{ before, event: _, after }| match (before.status, after.status) {
			(Due(owed), Due(left)) => left < owed
			_ => Bool.False
		},
	),
	Model.step_sometimes("an action is ignored", |{ before, event: _, after }| after == before),
]

## The app's `update` is the machine's `step`. `enabled` lists a small world
## for a search: two items, two sums of money.
machine : Model.Machine(Cart.Order, Cart.Action)
machine = {
	init: Cart.init,
	enabled: |order| {
		adds = if (order.lines.len() < 2) [Add({ item: "tea", cents: 300 }), Add({ item: "cup", cents: 500 })] else []
		adds.concat([Remove("tea"), Checkout, Pay(300), Pay(500), Ship])
	},
	step: Cart.update,
	rules,
}

## Every run of the small world.
expect Model.check(machine, { depth: 30 }).verdict == Holds(Exhausted)

## The columns `queries/actions.sql` selects: each action's number, and the
## action as the platform stored it.
Row : { seq : U64, payload : Str }

## A recording's rows as the app's actions: each payload read into the app's
## own type. An action this build does not have is an error.
decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Cart.Action), Str)
decode = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| {
		action : Try(Cart.Action, [InvalidJson(Str)])
		action = Json.parse(row.payload)
		action.map_err(|_| "record ${row.seq.to_str()} is not an action this build knows: ${row.payload}")
	},
)

expect decode({ meta: Dict.empty(), rows: [{ seq: 4, payload: "{\"Pay\":300}" }] }) == Ok([Pay(300)])

## What a recording is checked with. The machine needs the actions
## themselves, in the encoding `decode` reads: a recording made with hashed
## payloads holds none. The app's code takes any action in any state, so
## nothing is refused, and a run may stop anywhere: the recording says
## whether the run ended.
config : Model.TraceTarget(Cart.Order, Cart.Action, Row)
config = {
	name: "cart",
	machine,
	needs: [("payloads", ["full"]), ("payload_encoding", ["json"])],
	decode,
	allows: |_, _| Ok({}),
	finished: |_| Bool.True,
	examples: [Fuzz.saved({ name: "an order from cart to door", revision: "1", bytes: accepted })],
}

## The recordings beside this file, pinned as they are.
expect Model.check_recording(config, accepted) == Accepted({
	state: { lines: [{ item: "cup", cents: 500 }, { item: "tea", cents: 300 }], status: Shipped },
	reached: Model.goals(machine),
	unreached: [],
})

## A run that asks to ship before it pays: the app ignores the first `Ship`.
expect Model.check_recording(config, early_ship).is_accepted()

## The same recording against an `update` that ships whatever the status:
## the rule names the action that broke it.
careless : Model.Machine(Cart.Order, Cart.Action)
careless = {
	..machine,
	step: |order, action| match action {
		Ship => { ..order, status: Shipped }
		_ => Cart.update(order, action)
	},
}

expect Model.check_recording({ ..config, machine: careless }, early_ship) == Violated({
	rule: "an order is shipped only after it is paid",
	at: 2,
	event: Ship,
	before: { lines: [{ item: "tea", cents: 300 }], status: Due(300) },
	after: { lines: [{ item: "tea", cents: 300 }], status: Shipped },
})

## A recording made by a build with an action this build does not have is
## not a recording of this app.
expect Model.check_recording(config, newer_build) == Unreadable("row 2: record 3 is not an action this build knows: {\"Discount\":50}")

## A run stopped before its end record, and a run whose recorder dropped a
## record, are not whole. Each holds every action of `accepted`.
expect Model.check_recording(config, no_end) == Incomplete({ lost: 0, ended: Bool.False })

expect Model.check_recording(config, lost_record) == Incomplete({ lost: 1, ended: Bool.True })

## A recording made with hashed payloads holds no action to read.
expect Model.check_recording(config, hashed) == Unreadable("the recording's payloads is \"hashed\", and this machine needs \"full\"")

## Two-sided check via `Model.observed_machine` and `Model.trace_coverage`.
expect {
	observed_cart = Model.observed_machine({
		init: Cart.init,
		enabled: |_| [],
		step: Cart.update,
		expected: |order, action| Cart.update(order, action).status,
		equivalent: |a, b| a == b,
		rules: [Model.sometimes("reaches paid", |order| order.status == Paid)],
	})
	good = [
		{ action: Add({ item: "tea", cents: 300 }), observed: Open },
		{ action: Checkout, observed: Due(300) },
		{ action: Pay(300), observed: Paid },
	]
	bad = [{ action: Checkout, observed: Paid }]
	cov = Model.trace_coverage(
		observed_cart,
		good,
		|ev| match ev.action {
			Add(_) => "add"
			Remove(_) => "remove"
			Checkout => "checkout"
			Pay(_) => "pay"
			Ship => "ship"
		},
	)
	Model.check_trace(observed_cart, { allows: |_, _| Ok({}), finished: |_| Bool.True }, good).is_accepted()
		and !Model.check_trace(observed_cart, { allows: |_, _| Ok({}), finished: |_| Bool.True }, bad).is_accepted()
		and cov.reached == ["reaches paid"]
		and !cov.vacuous_pass
}

target = Model.trace_target(config)
