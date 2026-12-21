app [target] { star: platform "../../platform/main.roc" }

# Consolidated two-list queue example: model target and two model-driven
# benchmark workloads in one suite with no duplicated queue code.
#
#     roc test examples/queue/main.roc
#     roc build --debug examples/queue/main.roc --output=queue-bench
#     ./queue-bench bench
#     ./queue-bench --target=queue check

import star.Bench
import star.Model
import star.Star
import Queue
import QueueModel

## Every sequence of pushes and pops, to the end.
expect Model.check(QueueModel.machine, { depth: 20 }) == { verdict: Holds(Exhausted), states: 41, depth: 5 }

## Replaying the tour completes cleanly and reaches every declared goal.
expect Model.replay(QueueModel.machine, QueueModel.tour) == { trace: QueueModel.tour, state: QueueModel.machine.init, reached: Model.goals(QueueModel.machine), verdict: Completed }

sut_step : Queue.T, QueueModel.Event -> Queue.T
sut_step = |queue, event| match event {
	Push(item) => Queue.push(queue, item)
	Pop => Queue.pop(queue).1
}

## Push `n` items, then pop until empty; returns how many came out.
fill_and_drain : U64 -> U64
fill_and_drain = |n| {
	var $queue = Queue.empty
	var $i = 0
	while $i < n {
		$queue = Queue.push($queue, U64.to_u8_wrap($i))
		$i = $i + 1
	}
	var $popped = 0
	var $done = Bool.False
	while !$done {
		(item, rest) = Queue.pop($queue)
		$queue = rest
		match item {
			Ok(_) => {
				$popped = $popped + 1
			}
			Err(Empty) => {
				$done = Bool.True
			}
		}
	}
	$popped
}

## Keep `n` items queued and push one, pop one, `n` times: a steady state.
steady : Queue.T, U64 -> U64
steady = |start, n| {
	var $queue = start
	var $i = 0
	var $sum = 0
	while $i < n {
		$queue = Queue.push($queue, 7)
		(item, rest) = Queue.pop($queue)
		$queue = rest
		popped = match item {
			Ok(value) => value.to_u64()
			Err(Empty) => crash "steady: non-empty queue returned Empty after push"
		}
		$sum = $sum + popped
		$i = $i + 1
	}
	$sum
}

prefilled : U64 -> Queue.T
prefilled = |n| {
	var $queue = Queue.empty
	var $i = 0
	while $i < n {
		$queue = Queue.push($queue, 1)
		$i = $i + 1
	}
	$queue
}

target = Star.suite([
	Model.walk_target({
		name: "queue",
		machine: QueueModel.machine,
		examples: [Model.walk_example(QueueModel.machine, { name: "every goal", revision: "1", trace: QueueModel.tour })],
	}),
	Bench.workload({
		name: "fill then drain",
		cases: [250, 500, 1000, 2000, 4000, 8000],
		setup: |n| n,
		run: fill_and_drain,
	}),
	Bench.workload({
		name: "steady state",
		cases: [250, 500, 1000, 2000, 4000, 8000],
		setup: |n| { queue: prefilled(n), n },
		run: |input| steady(input.queue, input.n),
	}),
	Bench.from_model({
		name: "validated fill then drain",
		machine: QueueModel.machine,
		cases: [16, 32, 64, 128],
		plan: QueueModel.fill_drain_trace,
		require_goals: ["a pop turns the back list round"],
		mode: Apply,
		sut_init: Queue.empty,
		sut_step,
		finish: |q| q.front.len() + q.back.len(),
	}),
])
