import star.Model
import Queue

QueueModel := [].{
	State : { queue : Queue.T, items : List(U8) }

	Event : [Push(U8), Pop]

	## The model: the real queue beside a list of what it should hold, capped at
	## three items of two kinds during search so every reachable case is explored.
	machine : Model.Machine(State, Event)
	machine = {
		init: { queue: Queue.empty, items: [] },
		enabled: |state| if (state.items.len() < 3) [Push(1), Push(2), Pop] else [Pop],
		step: |state, event| match event {
			Push(item) => { queue: Queue.push(state.queue, item), items: state.items.append(item) }
			Pop => { queue: Queue.pop(state.queue).1, items: state.items.drop_first(1) }
		},
		rules: [
			Model.step_always("a pop returns the oldest item", |{ before, event, after: _ }| event != Pop or Queue.pop(before.queue).0 == before.items.first().map_err(|_| Empty)),
			Model.always("the queue holds its items in order", |state| state.queue.front.concat(Queue.turned(state.queue.back)) == state.items),
			Model.sometimes("the queue holds three items", |state| state.items.len() == 3),
			Model.step_sometimes("a pop turns the back list round", |{ before, event, after: _ }| event == Pop and before.queue.front.is_empty() and !before.queue.back.is_empty()),
			Model.step_sometimes("a pop finds the queue empty", |{ before, event, after: _ }| event == Pop and before.items.is_empty()),
		],
	}

	## One path that reaches every goal, kept as a regression and as the fuzz
	## target's example.
	tour : List(Event)
	tour = [Push(1), Push(2), Push(1), Pop, Pop, Pop, Pop]

	## Push `n` items, then pop `n` items.
	fill_drain_trace : U64 -> { setup : List(Event), timed : List(Event) }
	fill_drain_trace = |n| {
		var $timed = List.with_capacity(n * 2)
		var $i = 0.U64
		while $i < n {
			$timed = $timed.append(Push(U64.to_u8_wrap($i)))
			$i = $i + 1
		}
		var $j = 0.U64
		while $j < n {
			$timed = $timed.append(Pop)
			$j = $j + 1
		}
		{ setup: [], timed: $timed }
	}

	## Prefill `n` items during setup, then alternate push and pop `n` times.
	steady_trace : U64 -> { setup : List(Event), timed : List(Event) }
	steady_trace = |n| {
		var $setup = List.with_capacity(n)
		var $timed = List.with_capacity(n * 2)
		var $i = 0.U64
		while $i < n {
			$setup = $setup.append(Push(1))
			$timed = $timed.append(Push(2))
			$timed = $timed.append(Pop)
			$i = $i + 1
		}
		{ setup: $setup, timed: $timed }
	}
}
