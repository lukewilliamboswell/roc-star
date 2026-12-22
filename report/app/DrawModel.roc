import Chart
import ChartFrame
import Decode
import Fmt

DrawModel := [].{

	## The steps checked at each distance from the start, by where they led.
	frontier : List(Decode.Row), Decode.Row -> Chart.Layout
	frontier = |depth, run| {
		if depth.is_empty() {
			return ChartFrame.none("No state counts were recorded.")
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
						label: "${Decode.text(row, "depth")} from the start · ${Fmt.plural(Decode.uint(row, "new_states"), "new state", "new states")} · ${Fmt.grouped(Decode.uint(row, "revisited_transitions"))} led to a state seen before · ${Fmt.grouped(Decode.uint(row, "self_loops"))} changed nothing${
							if deadlocks > 0 {
								" · ${Fmt.plural(deadlocks, "state", "states")} with no further events"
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
			"Exhausted" => [RuleX(end + 0.55, "No new states after this", "var(--ok)")]
			"Bounded" => [RuleX(end + 0.55, "Search stopped here", "var(--warnc)")]
			_ => []
		}
		{
			..ChartFrame.blank,
			about: "${Fmt.plural(depth.fold(0.U64, |n, r| n + Decode.uint(r, "new_states")), "state", "states")} found, by the number of steps from the start.",
			x: { ..ChartFrame.axis("Steps from the start", "", [columns.fold(end, |least, c| least.min(c.at)) - 0.6, end + 0.6]), whole: True, pad: False },
			y: ChartFrame.counts("Steps checked", columns.map(|c| c.top)),
			marks: horizon.concat(columns.fold([], |out, c| out.concat(c.marks))),
			hits: columns.map(|c| c.hit),
			keys: [
				("new_states", { label: "New states", symbol: Fill, color: "var(--c0)" }),
				("revisited_transitions", { label: "Seen before", symbol: Fill, color: "var(--muted)" }),
				("self_loops", { label: "No change", symbol: Fill, color: "var(--warnc)" }),
			].keep_if(|(key, _)| depth.any(|row| Decode.uint(row, key) > 0)).map(|(_, k)| k),
		}
	}
}

expect {
	frame = DrawModel.frontier([[("depth", "0"), ("new_states", "1")], [("depth", "1"), ("new_states", "3"), ("self_loops", "2")]], [("extent", "Exhausted")])
	frame.hits.map(|h| h.y) == [1, 5] and frame.keys.map(|k| k.label) == ["New states", "No change"]
}
