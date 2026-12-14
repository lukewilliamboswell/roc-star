import star.Model

## The events `ledger.roc` makes, by their order and by their values: within
## an input, each transfer is reserved, then committed or released for the
## amount and the account it reserved, and the input closes its books. The
## records are the app's own, `scope = 'app'` in the suite's recording.
TransferOrder := [].{

	## What the app gives `Star.event!` with each event of a transfer.
	Entry : { transfer : U64, account : U64, amount : U64 }

	## `Gap` is the host's record that the worker dropped that many events.
	Event : [InputBegin, InputEnd, TransferBegin, TransferEnd, Reserved(Entry), Committed(Entry), Released(Entry), Closed, Gap(U64)]

	## `transfers` counts the open input's transfers, `held` is what the open
	## transfer reserved, and `reserved` and `settled` are the input's totals.
	State : {
		input : [Shut, Open],
		transfer : [Idle, Begun, Held, Settled],
		inputs : U64,
		transfers : U64,
		held : Entry,
		reserved : U64,
		settled : U64,
		closed : Bool,
	}

	nothing : Entry
	nothing = { transfer: 0, account: 0, amount: 0 }

	init : State
	init = { input: Shut, transfer: Idle, inputs: 0, transfers: 0, held: nothing, reserved: 0, settled: 0, closed: Bool.False }

	## Only the nesting of inputs and transfers. The order of the events
	## within a transfer, and their values, are left to the rules.
	refusal : State, Event -> Try({}, Str)
	refusal = |state, event| match event {
		Gap(dropped) => Err("the worker dropped ${dropped.to_str()} events, so the order after this is not known")
		InputBegin => if (state.input == Shut) Ok({}) else Err("an input is open")
		InputEnd => if (state.input == Shut) Err("no input is open") else if (state.transfer == Idle) Ok({}) else Err("a transfer is open")
		TransferBegin => if (state.input == Shut) Err("no input is open") else if (state.transfer == Idle) Ok({}) else Err("a transfer is open")
		Closed => if (state.input == Shut) Err("no input is open") else if (state.transfer == Idle) Ok({}) else Err("a transfer is open")
		TransferEnd | Reserved(_) | Committed(_) | Released(_) => if (state.transfer == Idle) Err("no transfer is open") else Ok({})
	}

	step : State, Event -> State
	step = |state, event| match event {
		InputBegin => { ..init, input: Open, inputs: state.inputs + 1 }
		InputEnd => { ..state, input: Shut }
		TransferBegin => { ..state, transfer: Begun, transfers: state.transfers + 1, held: nothing }
		TransferEnd => { ..state, transfer: Idle }
		Reserved(entry) => { ..state, transfer: Held, held: entry, reserved: state.reserved + entry.amount }
		Committed(entry) | Released(entry) => { ..state, transfer: Settled, settled: state.settled + entry.amount }
		Closed => { ..state, closed: Bool.True }
		Gap(_) => state
	}

	finished : State -> Bool
	finished = |state| state.input == Shut and state.inputs > 0

	rules : List(Model.Rule(State, Event, Bool))
	rules = [
		Model.step_always(
			"a transfer is committed or released only while it is reserved",
			|{ before, event, after: _ }| match event {
				Committed(_) | Released(_) => before.transfer == Held
				_ => Bool.True
			},
		),
		Model.step_always(
			"a transfer is reserved once, before anything else",
			|{ before, event, after: _ }| match event {
				Reserved(_) => before.transfer == Begun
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
		# The rules about values. No order of events breaks them.
		Model.step_always(
			"a transfer's number is its place in the input",
			|{ before, event, after: _ }| match event {
				Reserved(entry) => entry.transfer == before.transfers
				_ => Bool.True
			},
		),
		Model.step_always(
			"a transfer commits or releases the amount it reserved, on the same account",
			|{ before, event, after: _ }| match event {
				Committed(entry) | Released(entry) => before.transfer != Held or entry == before.held
				_ => Bool.True
			},
		),
		Model.step_always(
			"an input closes its books once, after its last transfer, with every amount it reserved settled",
			|{ before, event, after: _ }| match event {
				Closed => !before.closed and before.settled == before.reserved
				TransferBegin => !before.closed
				InputEnd => before.closed
				_ => Bool.True
			},
		),
		Model.step_sometimes(
			"a transfer is committed",
			|{ before: _, event, after: _ }| match event {
				Committed(_) => Bool.True
				_ => Bool.False
			},
		),
		Model.step_sometimes(
			"a transfer is released",
			|{ before: _, event, after: _ }| match event {
				Released(_) => Bool.True
				_ => Bool.False
			},
		),
		Model.step_sometimes("an input makes no transfer", |{ before, event, after: _ }| event == InputEnd and before.transfers == 0),
	]

	## A small world: inputs of at most two transfers of 1 or 2 on one
	## account, made by code that keeps the order and the amounts.
	machine : Model.Machine(State, Event)
	machine = {
		init,
		enabled: |state| match (state.input, state.transfer) {
			(Shut, _) => if (state.inputs < 2) [InputBegin] else []
			(Open, Idle) => if state.closed {
				[InputEnd]
			} else if state.transfers < 2 {
				[TransferBegin, Closed]
			} else {
				[Closed]
			}
			(Open, Begun) => [1, 2].map(|amount| Reserved({ transfer: state.transfers, account: 0, amount }))
			(Open, Held) => [Committed(state.held), Released(state.held)]
			(Open, Settled) => [TransferEnd]
		},
		step,
		rules,
	}

	## The columns `queries/app_events.sql` selects. `value` is the JSON of
	## what the app gave `Star.event!`, or empty.
	Row : { seq : U64, lost : U64, scope : Str, phase : Str, name : Str, worker_seq : U64, value : Str, dropped : U64 }

	## One member's rows as the app's events. A member that recorded no app
	## event is not a recording of the app: no events would break no rule.
	decode : List(U8) -> Try(List(Event), Str)
	decode = |bytes| {
		rows : List(Row)
		rows = Model.json_lines(bytes)?
		Model.in_sequence(rows, |row| row.seq)?
		Model.none_lost(rows, |row| row.lost)?
		kept = rows.keep_if(|row| row.scope == "app" or row.name == "app.gap")
		in_app_order(kept)?
		events = kept.map_try(
			|row| match (row.scope, row.phase, row.name) {
				("host", _, _) => Ok(Gap(row.dropped))
				(_, "begin", "$property") => Ok(InputBegin)
				(_, "end", "$property") => Ok(InputEnd)
				(_, "begin", "transfer") => Ok(TransferBegin)
				(_, "end", "transfer") => Ok(TransferEnd)
				(_, "point", "reserved") => Ok(Reserved(entry_of(row)?))
				(_, "point", "committed") => Ok(Committed(entry_of(row)?))
				(_, "point", "released") => Ok(Released(entry_of(row)?))
				(_, "point", "closed") => Ok(Closed)
				(_, phase, name) => Err("row ${row.seq.to_str()}: unknown app event ${phase} ${name}")
			},
		)?
		if (events.is_empty()) Err("the member recorded no app event") else Ok(events)
	}

	## The value of a row's event, read into the app's own type.
	entry_of : Row -> Try(Entry, Str)
	entry_of = |row| {
		if row.value.is_empty() {
			return Err("row ${row.seq.to_str()}: the ${row.name} event has no value")
		}
		parsed : Try(Entry, Str)
		parsed = Model.json_text(row.value)
		parsed.map_err(|problem| "row ${row.seq.to_str()}: the ${row.name} event's value is not a transfer's entry: ${problem}")
	}

	## The relay keeps the app's own order: within an input the app's numbers
	## run from 1 without a gap, until the worker's capture is full.
	in_app_order : List(Row) -> Try({}, Str)
	in_app_order = |rows| {
		var $due = 1
		for row in rows {
			if row.scope == "app" {
				if row.phase == "begin" and row.name == "$property" {
					$due = 1
				}
				if row.worker_seq != $due {
					return Err("row ${row.seq.to_str()}: the app's event ${row.worker_seq.to_str()} is recorded where its event ${$due.to_str()} was due")
				}
				$due = $due + 1
			}
		}
		Ok({})
	}
}

expect Model.check(TransferOrder.machine, { depth: 30 }) == { verdict: Holds(Exhausted), states: 73, depth: 14 }

## The rule a run of events breaks, and the index of the event that breaks it.
broken : List(TransferOrder.Event) -> Try({ rule : Str, at : U64 }, [NotViolated])
broken = |events| match Model.check_trace(TransferOrder.machine, { allows: TransferOrder.refusal, finished: TransferOrder.finished }, events) {
	Violated({ rule, at, event: _, before: _, after: _ }) => Ok({ rule, at })
	_ => Err(NotViolated)
}

# The rules about values: each of these runs keeps the order of events.
expect broken([InputBegin, TransferBegin, Reserved({ transfer: 1, account: 0, amount: 200 }), Released({ transfer: 1, account: 0, amount: 201 }), TransferEnd, Closed, InputEnd]) == Ok({ rule: "a transfer commits or releases the amount it reserved, on the same account", at: 3 })
expect broken([InputBegin, TransferBegin, Reserved({ transfer: 1, account: 0, amount: 5 }), Committed({ transfer: 1, account: 3, amount: 5 }), TransferEnd, Closed, InputEnd]) == Ok({ rule: "a transfer commits or releases the amount it reserved, on the same account", at: 3 })
expect broken([InputBegin, TransferBegin, Reserved({ transfer: 7, account: 0, amount: 5 })]) == Ok({ rule: "a transfer's number is its place in the input", at: 2 })
expect broken([InputBegin, InputEnd]) == Ok({ rule: "an input closes its books once, after its last transfer, with every amount it reserved settled", at: 1 })
