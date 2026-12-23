app [target] { star: platform "../../platform/main.roc" }

# Check a recorded run of a shop: replay every action the customer took
# through the app's own code, and hold each step to the shop's rules.
#
# Tests and searches run the inputs you or a machine thought of. A recording
# holds what happened in a run of the app, in the order it happened.
# `capture.sqlite` is a small one, with the tables a platform writes. A customer
# bought a cup and some tea, and before they had paid, somebody in the
# warehouse pressed Ship. The app ignored it.
#
# Run these from this directory:
#
#     roc build --fuzz main.roc
#     ./main validate capture.sqlite --query-file=queries/actions.sql
#
# The answer is `capture: passed`: no action broke a rule.
#
# To see it catch a bug, open Cart.roc and make `update` ship an order in any
# status: write `(_, Ship)` where it says `(Paid, Ship)`. Every test in that
# file still passes. Build and validate again, and the early press ships an
# order nobody has paid for:
#
#     capture: failed
#       recording rejected: Violated({ rule: "an order ships only after it is paid", at: 5 }) of 9 events; event 5: Ship; ...
#
# To check your own app, replace Cart.roc with the module that holds its
# state, write its rules below, and change the query to select its records.
# The manual's chapter "Observability for platform authors" describes the
# tables, for a platform that does not write them yet.

import star.Fuzz
import star.Model
import Cart
import "recordings/accepted.recording" as accepted : List(U8)

## The app's `update` is the `step`, so what is checked is the code that ran
## and not a description of it.
machine : Model.Machine(Cart.Order, Cart.Action)
machine = {
	init: Cart.new,
	step: Cart.update,
	# The events to try in a search. A recording brings its own.
	enabled: |_| [],
	rules: [
		# These must hold for every action in the recording.
		Model.step_always("an order ships only after it is paid", |{ before, event: _, after }| after.status != Shipped or before.status == Paid or before.status == Shipped),
		Model.step_always("an action never raises what is owed", |{ before, event: _, after }| owed(after) <= owed(before) or before.status == Open),
		# `validate` says whether the run did these, so that a recording in
		# which nothing much happened does not look like a thorough check.
		Model.sometimes("an order ships", |order| order.status == Shipped),
		Model.step_sometimes("a press of Ship is ignored", |{ before, event, after }| event == Ship and after == before),
	],
}

owed : Cart.Order -> U64
owed = |order| match order.status {
	Due(cents) => cents
	_ => 0
}

## One row of `queries/actions.sql`: the fields name the columns it selects.
Row : { seq : U64, payload : Str }

## Turn the rows back into actions. This shop's platform stores an action as
## JSON, so the builtin `Json` reads it into the app's own type. An action
## this version of the app does not have is an error, never a skipped row.
decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Cart.Action), Str)
decode = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| {
		action : Try(Cart.Action, [InvalidJson(Str)])
		action = Json.parse(row.payload)
		action.map_err(|_| "not an action this app knows: ${row.payload}")
	},
)

target = Model.trace_target({
	name: "shop-orders",
	machine,
	# Refuse a recording made with settings that leave out what `decode` reads.
	needs: [("payloads", ["full"]), ("payload_encoding", ["json"])],
	decode,
	# `update` takes any action at any time, and a customer may leave at any
	# time, so nothing is refused here: the rules do the judging.
	allows: |_, _| Ok({}),
	finished: |_| Bool.True,
	# The run above as `validate` saved it. `./main check` checks it again
	# after every change to the app, without the database.
	examples: [Fuzz.saved({ name: "a cup and some tea", revision: "1", bytes: accepted })],
})
