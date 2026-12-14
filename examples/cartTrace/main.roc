app [target] { star: platform "../../platform/main.roc" }

# An app's recorded actions, run through the app's own `update` function and
# checked against rules about the app's own state.
#
#     roc test main.roc
#     roc build --fuzz main.roc --output=cart
#     ./cart replay recordings/accepted.jsonl
#
# `Cart.roc` is the app's code and imports no platform. `queries/actions.sql`
# selects a recording's rows, and each file under `recordings/` holds the
# rows of one run as JSON lines.

import star.Fuzz
import star.Model
import Cart
import "recordings/accepted.jsonl" as accepted : List(U8)
import "recordings/early-ship.jsonl" as early_ship : List(U8)
import "recordings/newer-build.jsonl" as newer_build : List(U8)
import "recordings/no-end.jsonl" as no_end : List(U8)
import "recordings/lost-record.jsonl" as lost_record : List(U8)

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

## The columns `queries/actions.sql` selects: the app's actions and the
## host's end record. `lost` counts the records missing from the whole
## recording.
Row : { seq : U64, name : Str, payload : Try(Str, [Null]), lost : U64 }

## A recording's rows as the app's actions. The run must have lost no record
## and must close with the host's end record, which is checked here and is
## not an action.
decode : List(U8) -> Try(List(Cart.Action), Str)
decode = |bytes| {
	rows : List(Row)
	rows = Model.json_lines(bytes)?
	Model.none_lost(rows, |row| row.lost)?
	match rows.last() {
		Ok({ name: "run.end", .. }) => rows.drop_last(1).map_try(action_of)
		_ => Err("the recording does not close with run.end")
	}
}

## The payload is the action as JSON text, so it is parsed a second time,
## into the app's own type.
action_of : Row -> Try(Cart.Action, Str)
action_of = |row| match (row.name, row.payload) {
	("action", Ok(payload)) => Model.json_text(payload).map_err(|problem| "row ${row.seq.to_str()}: the payload is not an action: ${problem}")
	_ => Err("row ${row.seq.to_str()}: not an action: ${row.name}")
}

## The app's code takes any action in any state, so nothing is refused, and
## its run may stop anywhere: `decode` has already required the end record.
checks = {
	allows: |_, _| Ok({}),
	finished: |_| Bool.True,
}

verdict : List(U8) -> Try(Model.TraceVerdict(Cart.Order, Cart.Action), Str)
verdict = |bytes| Ok(Model.check_trace(machine, checks, decode(bytes)?))

## The recordings beside this file, pinned as they are.
expect verdict(accepted) == Ok(
	Accepted({
		state: { lines: [{ item: "cup", cents: 500 }, { item: "tea", cents: 300 }], status: Shipped },
		reached: Model.goals(machine),
		unreached: [],
	}),
)

## A run that asks to ship before it pays: the app ignores the first `Ship`.
expect verdict(early_ship).map_ok(|found| found.is_accepted()) == Ok(Bool.True)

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

expect decode(early_ship).map_ok(|actions| Model.check_trace(careless, checks, actions)) == Ok(
	Violated({
		rule: "an order is shipped only after it is paid",
		at: 2,
		event: Ship,
		before: { lines: [{ item: "tea", cents: 300 }], status: Due(300) },
		after: { lines: [{ item: "tea", cents: 300 }], status: Shipped },
	}),
)

## A recording made by a build with an action this build does not have, one
## cut before its end record, and one that lost a record are not recordings
## of this app.
expect verdict(newer_build) == Err("row 3: the payload is not an action: Invalid JSON (Discount: number): {\"Discount\":50}")

expect verdict(no_end) == Err("the recording does not close with run.end")

expect verdict(lost_record) == Err("the recording lost 1 record")

target = Model.trace_target({
	name: "cart",
	machine,
	decode,
	allows: checks.allows,
	finished: checks.finished,
	examples: [Fuzz.saved({ name: "an order from cart to door", revision: "1", bytes: accepted })],
})
