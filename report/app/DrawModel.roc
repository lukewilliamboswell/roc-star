import Chart
import ChartFrame
import Decode
import Fmt

DrawModel := [].{

	## New states, revisits and self-loops at each search depth, stacked.
	frontier : List(Decode.Row), Decode.Row -> Chart.Layout
	frontier = |depth, run| {
		if depth.is_empty() {
			return ChartFrame.none("No frontier counts recorded.")
		}
		series = [("new_states", "var(--c0)"), ("revisited_transitions", "var(--muted)"), ("self_loops", "var(--warnc)")]
		columns = depth.map(
			|row| {
				at = Decode.number(row, "depth") ?? 0
				stack = series.fold(
					{ y: 0.F64, out: [] },
					|held, (key, color)| {
						n = Decode.uint(row, key).to_f64()
						if n == 0 {
							held
						} else {
							{ y: held.y + n, out: held.out.append(Column({ x: at, from: held.y, to: held.y + n, step: 1, color })) }
						}
					},
				)
				deadlocks = Decode.uint(row, "deadlocks")
				{
					at,
					top: stack.y,
					marks: stack.out,
					hit: {
						id: "",
						label: "Depth ${Decode.text(row, "depth")} · ${Fmt.plural(Decode.uint(row, "new_states"), "new state", "new states")} · ${Fmt.grouped(Decode.uint(row, "revisited_transitions"))} revisited · ${Fmt.plural(Decode.uint(row, "self_loops"), "self-loop", "self-loops")}${
							if deadlocks > 0 {
								" · ${Fmt.plural(deadlocks, "deadlock", "deadlocks")}"
							} else {
								""
							}
						}",
						x: at,
						y: stack.y,
						reach: Above,
					},
				}
			},
		)
		end = columns.fold(0.F64, |most, c| most.max(c.at))
		horizon = match Decode.text(run, "extent") {
			"Exhausted" => [RuleX(end + 0.55, "All states reached", "var(--ok)")]
			"Bounded" => [RuleX(end + 0.55, "Depth limit", "var(--warnc)")]
			_ => []
		}
		{
			..ChartFrame.blank,
			about: "${Fmt.plural(depth.fold(0.U64, |n, r| n + Decode.uint(r, "new_states")), "state", "states")} found over ${Fmt.plural(depth.len(), "depth", "depths")}.",
			x: { ..ChartFrame.axis("Search depth", "", [columns.fold(end, |least, c| least.min(c.at)) - 0.6, end + 0.6]), whole: True, pad: False },
			y: ChartFrame.counts("States and transitions", columns.map(|c| c.top)),
			marks: horizon.concat(columns.fold([], |out, c| out.concat(c.marks))),
			hits: columns.map(|c| c.hit),
			keys: [
				{ label: "New states", symbol: Fill, color: "var(--c0)" },
				{ label: "Revisited", symbol: Fill, color: "var(--muted)" },
				{ label: "Self-loops", symbol: Fill, color: "var(--warnc)" },
			],
		}
	}
}

expect {
	frame = DrawModel.frontier([[("depth", "0"), ("new_states", "1")], [("depth", "1"), ("new_states", "3"), ("self_loops", "2")]], [("extent", "Exhausted")])
	frame.hits.map(|h| h.y) == [1, 5] and frame.keys.len() == 3
}
