import star.Model

## The order of the events `ledger.roc` marks: within an input, each transfer
## is reserved, then committed or released, before it ends. The records are
## the app's own, `scope = 'app'` in the suite's recording.
TransferOrder := [].{

	## `Gap` is the host's record that the worker dropped that many events.
	Event : [InputBegin, InputEnd, TransferBegin, TransferEnd, Reserved, Committed, Released, Gap(U64)]

	## `transfers` counts the open input's transfers.
	State : { input : [Closed, Open], transfer : [Idle, Begun, Held, Settled], inputs : U64, transfers : U64 }

	init : State
	init = { input: Closed, transfer: Idle, inputs: 0, transfers: 0 }

	## Only the nesting of inputs and transfers. The order of the marks
	## within a transfer is left to the rules.
	refusal : State, Event -> Try({}, Str)
	refusal = |state, event| match event {
		Gap(dropped) => Err("the worker dropped ${dropped.to_str()} events, so the order after this is not known")
		InputBegin => if (state.input == Closed) Ok({}) else Err("an input is open")
		InputEnd => if (state.input == Closed) Err("no input is open") else if (state.transfer == Idle) Ok({}) else Err("a transfer is open")
		TransferBegin => if (state.input == Closed) Err("no input is open") else if (state.transfer == Idle) Ok({}) else Err("a transfer is open")
		TransferEnd | Reserved | Committed | Released => if (state.transfer == Idle) Err("no transfer is open") else Ok({})
	}

	step : State, Event -> State
	step = |state, event| match event {
		InputBegin => { ..state, input: Open, inputs: state.inputs + 1, transfers: 0 }
		InputEnd => { ..state, input: Closed }
		TransferBegin => { ..state, transfer: Begun, transfers: state.transfers + 1 }
		TransferEnd => { ..state, transfer: Idle }
		Reserved => { ..state, transfer: Held }
		Committed | Released => { ..state, transfer: Settled }
		Gap(_) => state
	}

	finished : State -> Bool
	finished = |state| state.input == Closed and state.inputs > 0

	rules : List(Model.Rule(State, Event, Bool))
	rules = [
		Model.step_always(
			"a transfer is committed or released only while it is reserved",
			|{ before, event, after: _ }| match event {
				Committed | Released => before.transfer == Held
				_ => Bool.True
			},
		),
		Model.step_always(
			"a transfer is reserved once, before anything else",
			|{ before, event, after: _ }| match event {
				Reserved => before.transfer == Begun
				_ => Bool.True
			},
		),
		Model.step_always(
			"a transfer ends settled",
			|{ before, event, after: _ }| match event {
				TransferEnd => before.transfer == Settled
				_ => Bool.True
			},
		),
		Model.step_sometimes("a transfer is committed", |{ before: _, event, after: _ }| event == Committed),
		Model.step_sometimes("a transfer is released", |{ before: _, event, after: _ }| event == Released),
		Model.step_sometimes("an input makes no transfer", |{ before, event, after: _ }| event == InputEnd and before.transfers == 0),
	]

	## A small world: inputs of at most two transfers, made by code that
	## keeps the order.
	machine : Model.Machine(State, Event)
	machine = {
		init,
		enabled: |state| match (state.input, state.transfer) {
			(Closed, _) => if (state.inputs < 2) [InputBegin] else []
			(Open, Idle) => if (state.transfers < 2) [TransferBegin, InputEnd] else [InputEnd]
			(Open, Begun) => [Reserved]
			(Open, Held) => [Committed, Released]
			(Open, Settled) => [TransferEnd]
		},
		step,
		rules,
	}

	## The columns `queries/app_events.sql` selects.
	Row : { seq : U64, lost : U64, scope : Str, phase : Str, name : Str, dropped : U64 }

	## One member's rows as the app's events. A member that recorded no app
	## event is not a recording of the app: no events would break no rule.
	decode : List(U8) -> Try(List(Event), Str)
	decode = |bytes| {
		rows : List(Row)
		rows = Model.json_lines(bytes)?
		Model.in_sequence(rows, |row| row.seq)?
		Model.none_lost(rows, |row| row.lost)?
		events = rows.keep_if(|row| row.scope == "app" or row.name == "app.gap").map_try(
			|row| match (row.scope, row.phase, row.name) {
				("host", _, _) => Ok(Gap(row.dropped))
				(_, "begin", "$property") => Ok(InputBegin)
				(_, "end", "$property") => Ok(InputEnd)
				(_, "begin", "transfer") => Ok(TransferBegin)
				(_, "end", "transfer") => Ok(TransferEnd)
				(_, "point", "reserved") => Ok(Reserved)
				(_, "point", "committed") => Ok(Committed)
				(_, "point", "released") => Ok(Released)
				(_, phase, name) => Err("row ${row.seq.to_str()}: unknown app event ${phase} ${name}")
			},
		)?
		if (events.is_empty()) Err("the member recorded no app event") else Ok(events)
	}
}

expect Model.check(TransferOrder.machine, { depth: 30 }) == { verdict: Holds(Exhausted), states: 25, depth: 12 }
