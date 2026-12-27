import Decode
import Chart
import ChartFrame
import Fmt
import Outcome

DrawFuzz := [].{

	## Milliseconds on an axis that picks its own unit.
	ms : F64 -> F64
	ms = |value| value * 1000000

	seconds : F64 -> Str
	seconds = |value| "${Fmt.fixed(value / 1000, 2)} s"

	coverage : List(Decode.Row), List(Decode.Row) -> Chart.Layout
	coverage = |ticks, goal_rows| {
		observed = ticks.fold(
			[],
			|points, row| match Decode.number(row, "cov_edges") {
				Ok(edges) => points.append((Decode.number(row, "elapsed_ms") ?? 0, edges))
				Err(_) => points
			},
		)
		if observed.is_empty() {
			return ChartFrame.none("No coverage was recorded.")
		}
		end = Decode.number(ticks.last() ?? [], "elapsed_ms") ?? 0
		high = observed.fold(0.F64, |most, (_, edges)| most.max(edges))
		path = observed.map(|(at, edges)| (DrawFuzz.ms(at), edges))
		(first_x, _) = path.first() ?? (0, 0)
		(last_x, _) = path.last() ?? (0, 0)
		# Examples can reach a goal before the campaign clock starts.
		reached = goal_rows.keep_if(|g| Decode.text(g, "reached") == "1")
		timed = reached.fold(
			[],
			|out, g| match Decode.number(g, "first_elapsed_ms") {
				Ok(at) => out.append({ at, name: Decode.text(g, "name"), id: Decode.text(g, "witness_id") })
				Err(_) => out
			},
		)
		# A goal sits on the curve, at the coverage known when it was reached.
		edges_at = |at| observed.fold(
			0.F64,
			|held, (sample, edges)| if sample <= at {
				edges
			} else {
				held
			},
		)
		{
			..ChartFrame.blank,
			about: "The inputs reached ${Fmt.compact(high)} branches in ${DrawFuzz.seconds(end)}. ${Fmt.plural(reached.len(), "goal was", "goals were")} reached.",
			x: { ..ChartFrame.axis("Time", "ns", [0, DrawFuzz.ms(end.max(1))].concat(timed.map(|g| DrawFuzz.ms(g.at)))), pad: False },
			y: ChartFrame.counts("Branches", [high]),
			marks: [Area(path.concat([(last_x, 0), (first_x, 0)]), "var(--c0)", 0.12), Poly(path, ChartFrame.line("var(--c0)", 2))].concat(
				if path.len() == 1 {
					path.map(|(x, y)| Sign(x, y, Dot, "var(--c0)"))
				} else {
					[]
				},
			).concat(timed.map(|g| Sign(DrawFuzz.ms(g.at), edges_at(g.at), Diamond, "var(--ok)"))),
			hits: timed.map(
				|g| {
					id: g.id,
					label: "Goal reached: ${g.name} at ${DrawFuzz.seconds(g.at)}${
						if g.id.is_empty() {
							""
						} else {
							". Select it to inspect the input."
						}
					}",
					x: DrawFuzz.ms(g.at),
					y: edges_at(g.at),
					reach: Near,
				},
			).concat(observed.map(|(at, edges)| { id: "", label: "${DrawFuzz.seconds(at)} · ${Fmt.compact(edges)} coverage edges", x: DrawFuzz.ms(at), y: edges, reach: Above })),
			keys: if timed.is_empty() {
				[]
			} else {
				[{ label: "Branches reached", symbol: Line, color: "var(--c0)" }, { label: "Goal first reached (time recorded)", symbol: Diamond, color: "var(--ok)" }]
			},
		}
	}

	## The share of attempted inputs represented by each outcome between two
	## committed ticks. Stacked bottom-to-top: Accepted (green), Property-rejected
	## (amber), Decode-rejected (red), Unclassified (muted).
	rejections : List(Decode.Row) -> Chart.Layout
	rejections = |ticks| {
		if ticks.is_empty() {
			return ChartFrame.none("No progress was recorded.")
		}
		last = Decode.uint(ticks.last() ?? [], "elapsed_ms").max(1)
		segments = ticks.map_with_index(
			|row, i| {
				previous = if i == 0 {
					[]
				} else {
					ticks.get(i - 1) ?? []
				}
				delta = |key| {
					end = Decode.uint(row, key)
					start = Decode.uint(previous, key)
					if end >= start {
						end - start
					} else {
						0
					}
				}
				attempts = delta("attempted")
				acc = delta("accepted")
				prop = delta("property_rejected")
				dec = delta("decode_rejected")
				classified = acc + prop + dec
				unclass = if attempts > classified {
					attempts - classified
				} else {
					0
				}
				elapsed = Decode.uint(row, "elapsed_ms").to_f64()
				start = Decode.uint(previous, "elapsed_ms").to_f64()
				total = attempts.max(classified).max(1).to_f64()
				percent = |n| n.to_f64() * 100 / total
				(x0, x1) = (DrawFuzz.ms(start), DrawFuzz.ms(elapsed))
				stack = [(acc, "var(--ok)"), (prop, "var(--warnc)"), (dec, "var(--bad)"), (unclass, "var(--muted)")].fold(
					{ y: 0.F64, out: [] },
					|held, (n, color)|
						if n == 0 {
							held
						} else {
							{ y: held.y + percent(n), out: held.out.append(Span({ x0, x1, y0: held.y, y1: held.y + percent(n) }, color, 1)) }
						},
				)
				fraction = |n| Fmt.fixed(percent(n), 1)
				{
					marks: stack.out,
					hit: {
						id: "",
						label: "${DrawFuzz.seconds(start)} to ${DrawFuzz.seconds(elapsed)} · ${Fmt.plural(attempts, "input", "inputs")} · ${fraction(acc)}% kept · ${fraction(prop)}% rejected by the target · ${fraction(dec)}% did not decode",
						x: (x0 + x1) / 2,
						y: 50,
						reach: Within({ x0, x1, y0: 0, y1: 100 }),
					},
				}
			},
		)
		final = ticks.last() ?? []
		{
			..ChartFrame.blank,
			about: "${Fmt.grouped(Decode.uint(final, "accepted"))} of ${Fmt.plural(Decode.uint(final, "attempted"), "input", "inputs")} were kept.",
			height: 120,
			x: { ..ChartFrame.axis("Time", "ns", [0, DrawFuzz.ms(last.to_f64())]), pad: False },
			y: { ..ChartFrame.axis("Share of inputs", "%", [0, 100]), pad: False },
			marks: segments.fold([], |out, s| out.concat(s.marks)),
			hits: segments.map(|s| s.hit),
			keys: [
				("accepted", { label: "Kept", symbol: Fill, color: "var(--ok)" }),
				("property_rejected", { label: "Rejected by the target", symbol: Fill, color: "var(--warnc)" }),
				("decode_rejected", { label: "Did not decode", symbol: Fill, color: "var(--bad)" }),
			].keep_if(|(key, _)| Decode.uint(final, key) > 0).map(|(_, k)| k).concat(
				if DrawFuzz.has_unclassified(ticks) {
					[{ label: "Not recorded", symbol: Fill, color: "var(--muted)" }]
				} else {
					[]
				},
			),
		}
	}

	has_unclassified : List(Decode.Row) -> Bool
	has_unclassified = |ticks| ticks.any(
		|row| {
			attempts = Decode.uint(row, "attempted")
			classified = Decode.uint(row, "accepted") + Decode.uint(row, "property_rejected") + Decode.uint(row, "decode_rejected")
			attempts > classified
		},
	)

	region_depth : List(Decode.Row), Decode.Row -> U64
	region_depth = |all, row| {
		by_id = Dict.from_list(all.map(|r| (Decode.text(r, "region_id"), Decode.text(r, "parent_region_id"))))
		var $parent = Decode.text(row, "parent_region_id")
		var $depth = 0.U64
		while !$parent.is_empty() and $depth < 4 {
			$depth = $depth + 1
			$parent = by_id.get($parent) ?? ""
		}
		$depth
	}

	## The longest bar of a set, so that bars can be compared with each other.
	region_scale : List(Decode.Row) -> F64
	region_scale = |rows| rows.fold(1.F64, |most, r| most.max(Decode.number(r, "peak_live_bytes") ?? 0).max(Decode.number(r, "baseline_peak_live_bytes") ?? 0))

	## One region's memory on a track that `scale` bytes fill, with a line at
	## its baseline.
	region_bullet : Decode.Row, U64, F64 -> Str
	region_bullet = |r, depth, scale| {
		name = "${
			if depth == 0 {
				""
			} else {
				"↳ "
			}
		}${Outcome.region(Decode.text(r, "name"))}"
		value = Decode.number(r, "peak_live_bytes")
		baseline = Decode.number(r, "baseline_peak_live_bytes")
		percent = |n| Fmt.fixed((n / scale.max(1) * 100).min(100), 1)
		track = |now, over, mark| "<span class=\"chart-bullet-track\" aria-hidden=\"true\"><i class=\"${
			if over {
				"over"
			} else {
				""
			}
		}\" style=\"width:${percent(now)}%\"></i>${mark}</span>"
		(note, bar) = match (value, baseline) {
			(Ok(now), Ok(base)) => (
				if now == base {
					"${Fmt.unit(now, "bytes")}, the same as the baseline"
				} else {
					"${Fmt.unit(now, "bytes")}, ${
						if now > base {
							"above"
						} else {
							"below"
						}
					} the ${Fmt.unit(base, "bytes")} baseline"
				},
				track(now, now > base, "<b style=\"left:${percent(base)}%\"></b>"),
			)
			(Ok(now), Err(_)) => ("${Fmt.unit(now, "bytes")}, no baseline", track(now, False, ""))
			_ => ("Memory not recorded", "")
		}
		"<div class=\"chart-bullet\"><span class=\"chart-bullet-name\" style=\"padding-left:${(depth * 18).to_str()}px\">${Fmt.xml(name)}</span><span class=\"chart-bullet-note\">${Fmt.xml(note)}</span>${bar}</div>"
	}

	## Events the diagram has room for.
	lane_limit : U64
	lane_limit = 60

	trace_swimlane : List(Decode.Row) -> Chart.Layout
	trace_swimlane = |events| {
		shown = events.take_first(DrawFuzz.lane_limit)
		if shown.is_empty() {
			return ChartFrame.none("No trace events were recorded.")
		}
		lane_of = |r| {
			name = Decode.text(r, "region_name")
			if name.is_empty() {
				"No region"
			} else {
				Outcome.region(name)
			}
		}
		lanes = shown.fold(
			[],
			|acc, r| if acc.contains(lane_of(r)) {
				acc
			} else {
				acc.append(lane_of(r))
			},
		)
		key_of = |kind| match kind {
			"begin" => { label: "Region begins", symbol: Triangle, color: "var(--ok)" }
			"end" => { label: "Region ends", symbol: Square, color: "var(--c1)" }
			_ => { label: "Mark", symbol: Dot, color: "var(--c0)" }
		}
		dots = shown.map_with_index(
			|r, i| {
				kind = Decode.text(r, "event_kind")
				x = (i + 1).to_f64()
				y = 0 - (lanes.find_first_index(|lane| lane == lane_of(r)) ?? 0).to_f64()
				key = key_of(kind)
				{ key, mark: Sign(x, y, key.symbol, key.color), hit: { id: "", label: "Step ${Decode.text(r, "seq")} · ${lane_of(r)} · ${key.label}: ${Outcome.region(Decode.text(r, "name"))}", x, y, reach: Near } }
			},
		)
		{
			..ChartFrame.blank,
			about: "${
				if events.len() > shown.len() {
					"The first ${shown.len().to_str()} of ${Fmt.plural(events.len(), "event", "events")}"
				} else {
					Fmt.plural(shown.len(), "event", "events")
				}
			} in ${Fmt.plural(lanes.len(), "region", "regions")}.",
			height: 30 * lanes.len(),
			x: { ..ChartFrame.axis("Event in order", "", [0.5, shown.len().to_f64() + 0.5]), pad: False, whole: True },
			y: ChartFrame.down("", lanes),
			marks: dots.map(|d| d.mark),
			hits: dots.map(|d| d.hit),
			keys: dots.fold(
				[],
				|keys, d| if keys.any(|k| k.label == d.key.label) {
					keys
				} else {
					keys.append(d.key)
				},
			),
		}
	}
}

regions = [
	[("name", "decode"), ("peak_live_bytes", "50"), ("baseline_peak_live_bytes", "100")],
	[("name", "decode"), ("peak_live_bytes", "150"), ("baseline_peak_live_bytes", "100")],
]

## Every bar uses one scale, so bars can be compared. They were all full width.
expect {
	bars = regions.map(|r| DrawFuzz.region_bullet(r, 0, DrawFuzz.region_scale(regions)))
	bars.map(|s| s.contains("width:33.3%")) == [True, False] and bars.map(|s| s.contains("class=\"over\" style=\"width:100.0%")) == [False, True] and bars.all(|s| s.contains("left:66.7%"))
}

expect DrawFuzz.region_bullet([("name", "decode"), ("peak_live_bytes", "50")], 0, 100).contains("no baseline")

## A goal's marker is on the curve and can be selected; samples only read out.
expect {
	frame = DrawFuzz.coverage([[("elapsed_ms", "10"), ("cov_edges", "17")], [("elapsed_ms", "20"), ("cov_edges", "18")]], [[("name", "full"), ("reached", "1"), ("first_elapsed_ms", "15"), ("witness_id", "9")]])
	frame.hits.map(|h| (h.id, h.y)) == [("9", 17), ("", 17), ("", 18)] and frame.y.whole
}
