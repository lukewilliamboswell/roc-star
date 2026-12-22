import Chart
import ChartFrame
import Decode
import Fmt

DrawModel := [].{

	## The states first found at each distance from the start.
	frontier : List(Decode.Row), Decode.Row -> Chart.Layout
	frontier = |depth, run| {
		if depth.is_empty() {
			return ChartFrame.none("No state counts were recorded.")
		}
		columns = depth.map(
			|row| {
				at = Decode.number(row, "depth") ?? 0
				found = Decode.uint(row, "new_states")
				deadlocks = Decode.uint(row, "deadlocks")
				place = if at == 0 {
					"At the start"
				} else {
					"${Fmt.plural(Decode.uint(row, "depth"), "step", "steps")} from the start"
				}
				{
					at,
					top: found.to_f64(),
					hit: {
						id: "",
						label: "${place} · ${
							if at == 0 {
								Fmt.plural(found, "start state", "start states")
							} else {
								Fmt.plural(found, "new state", "new states")
							}
						}${
							if deadlocks > 0 {
								" · ${Fmt.plural(deadlocks, "state", "states")} with no further events"
							} else {
								""
							}
						}",
						x: at,
						y: found.to_f64(),
						reach: Above,
					},
				}
			},
		)
		end = columns.fold(0.F64, |most, c| most.max(c.at))
		horizon = match Decode.text(run, "extent") {
			"Exhausted" => [RuleX(end + 0.55, "No new states after this", "var(--ok)")]
			"Bounded" => [RuleX(end + 0.55, "Search stopped here", "var(--warnc)")]
			_ => []
		}
		starts = depth.keep_if(|r| Decode.uint(r, "depth") == 0).fold(0.U64, |n, r| n + Decode.uint(r, "new_states"))
		{
			..ChartFrame.blank,
			about: "${Fmt.plural(depth.fold(0.U64, |n, r| n + Decode.uint(r, "new_states")), "state", "states")} by the number of steps from the start${
				if starts > 0 {
					", ${Fmt.plural(starts, "start state", "start states")} included"
				} else {
					""
				}
			}. A state counts once, at its shortest distance.",
			x: { ..ChartFrame.axis("Steps from the start", "", [columns.fold(end, |least, c| least.min(c.at)) - 0.6, end + 0.6]), whole: True, pad: False },
			y: ChartFrame.counts("New states", columns.map(|c| c.top * 1.15)),
			marks: horizon.concat(columns.keep_if(|c| c.top > 0).map(|c| Column({ x: c.at, from: 0, to: c.top, step: 1, color: if (c.at == 0) "var(--muted)" else "var(--c0)" }))),
			hits: columns.map(|c| c.hit),
			keys: [
				{ label: "Start state", symbol: Fill, color: "var(--muted)" },
				{ label: "New states", symbol: Fill, color: "var(--c0)" },
			].keep_if(|k| columns.any(|c| c.top > 0 and (c.at == 0) == (k.label == "Start state"))),
		}
	}
}

## A step back to a state seen before, or to the same one, finds no state.
expect {
	frame = DrawModel.frontier([[("depth", "0"), ("new_states", "1")], [("depth", "1"), ("new_states", "3"), ("self_loops", "2"), ("revisited_transitions", "4")]], [("extent", "Exhausted")])
	frame.hits.map(|h| h.y) == [1, 3] and frame.keys.map(|k| k.label) == ["Start state", "New states"] and frame.hits.map(|h| h.label) == ["At the start · 1 start state", "1 step from the start · 3 new states"]
}
