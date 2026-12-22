import Decode
import Chart
import ChartFrame
import Fmt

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
			return ChartFrame.none("No coverage samples.")
		}
		end = Decode.number(ticks.last() ?? [], "elapsed_ms") ?? 0
		high = observed.fold(0.F64, |most, (_, edges)| most.max(edges))
		path = observed.map(|(at, edges)| (DrawFuzz.ms(at), edges))
		(first_x, _) = path.first() ?? (0, 0)
		(last_x, _) = path.last() ?? (0, 0)
		reached = goal_rows.fold(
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
			about: "Coverage rose to ${Fmt.compact(high)} edges in ${DrawFuzz.seconds(end)}. ${Fmt.plural(reached.len(), "goal was", "goals were")} reached.",
			x: { ..ChartFrame.axis("Time", "ns", [0, DrawFuzz.ms(end.max(1))].concat(reached.map(|g| DrawFuzz.ms(g.at)))), pad: False },
			y: ChartFrame.counts("Coverage edges", [high]),
			marks: [Area(path.concat([(last_x, 0), (first_x, 0)]), "var(--c0)", 0.12), Poly(path, ChartFrame.line("var(--c0)", 2))].concat(
				if path.len() == 1 {
					path.map(|(x, y)| Sign(x, y, Dot, "var(--c0)"))
				} else {
					[]
				},
			).concat(reached.map(|g| Sign(DrawFuzz.ms(g.at), edges_at(g.at), Diamond, "var(--ok)"))),
			hits: reached.map(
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
			keys: if reached.is_empty() {
				[]
			} else {
				[{ label: "Coverage", symbol: Line, color: "var(--c0)" }, { label: "Goal first reached", symbol: Diamond, color: "var(--ok)" }]
			},
		}
	}

	## The share of attempted inputs represented by each outcome between two
	## committed ticks. Stacked bottom-to-top: Accepted (green), Property-rejected
	## (amber), Decode-rejected (red), Unclassified (muted).
	rejections : List(Decode.Row) -> Chart.Layout
	rejections = |ticks| {
		if ticks.is_empty() {
			return ChartFrame.none("No throughput samples.")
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
						label: "${DrawFuzz.seconds(start)} to ${DrawFuzz.seconds(elapsed)} · ${Fmt.plural(attempts, "attempt", "attempts")} · ${fraction(acc)}% accepted · ${fraction(prop)}% property rejects · ${fraction(dec)}% decode rejects",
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
			about: "${Fmt.grouped(Decode.uint(final, "accepted"))} of ${Fmt.plural(Decode.uint(final, "attempted"), "attempted input", "attempted inputs")} were accepted.",
			height: 120,
			x: { ..ChartFrame.axis("Time", "ns", [0, DrawFuzz.ms(last.to_f64())]), pad: False },
			y: { ..ChartFrame.axis("Share of inputs", "%", [0, 100]), pad: False },
			marks: segments.fold([], |out, s| out.concat(s.marks)),
			hits: segments.map(|s| s.hit),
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

	goals : List(Decode.Row), Str -> Chart.Layout
	goals = |rows, selected_witness| {
		if rows.is_empty() {
			return ChartFrame.none("No goals were declared.")
		}
		sorted = rows.sort_with(
			|a, b| {
				ha = Decode.uint(a, "hit_inputs")
				hb = Decode.uint(b, "hit_inputs")
				if ha < hb {
					Before
				} else if ha > hb {
					After
				} else {
					Same
				}
			},
		)
		items = sorted.map_with_index(
			|r, i| {
				hits = Decode.uint(r, "hit_inputs")
				name = Decode.text(r, "name")
				shown_name = match name.split_first("crash:") {
					Ok({ before, after }) if before.is_empty() and !after.is_empty() => "${after} (crash)"
					_ => name
				}
				src = Decode.text(r, "first_source")
				# A log axis has no zero: goals never reached stand left of 1.
				x = if hits == 0 {
					0.5
				} else {
					hits.to_f64()
				}
				y = 0 - i.to_f64()
				count = if hits == 0 {
					"Never reached"
				} else {
					Fmt.plural(hits, "input", "inputs")
				}
				{
					name: shown_name,
					x,
					marks: if hits == 0 {
						[Sign(x, y, Cross, "var(--bad)"), Note(x, y, count, "var(--bad)")]
					} else {
						[Poly([(0.5, y), (x, y)], ChartFrame.line("var(--c0)", 2)), Sign(x, y, Dot, "var(--c0)"), Note(x, y, count, "var(--muted)")]
					},
					hit: {
						id: Decode.text(r, "witness_id"),
						label: "${shown_name} · ${count}${
							if src.is_empty() {
								""
							} else {
								" · first in ${src}"
							}
						}",
						x,
						y,
						reach: Within({ x0: 0.5, x1: 1000000000000, y0: y + 0.5, y1: y - 0.5 }),
					},
				}
			},
		)
		most = items.fold(1.F64, |m, item| m.max(item.x))
		never = sorted.count_if(|r| Decode.uint(r, "hit_inputs") == 0)
		{
			..ChartFrame.blank,
			about: "${Fmt.plural(rows.len(), "goal", "goals")}, rarest first. ${Fmt.grouped(never)} never reached.",
			height: 30 * items.len(),
			x: { ..ChartFrame.axis("Inputs that reached the goal", "", [0.4, most * 4]), log: True, whole: True, pad: False },
			y: ChartFrame.down("", items.map(|item| item.name)),
			marks: items.fold([], |out, item| out.concat(item.marks)),
			hits: items.map(|item| item.hit),
			selected: selected_witness,
		}
	}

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

	scope_label : Str -> Str
	scope_label = |kind| match kind {
		"p50" => "median input"
		"p95" => "95th percentile input"
		"max" => "largest input"
		"" => ""
		other => other.replace_each("_", " ")
	}

	## One region against its own baseline. Every bar is drawn as a share of
	## its baseline, which is the tick at the same place in each row, so a bar
	## past the tick has grown. Without a baseline there is nothing to compare
	## and no bar is drawn.
	region_bullet : Decode.Row, U64 -> Str
	region_bullet = |r, depth| {
		scope = DrawFuzz.scope_label(Decode.text(r, "scope_kind"))
		name = "${
			if depth == 0 {
				""
			} else {
				"↳ "
			}
		}${Decode.text(r, "name")}"
		value = Decode.number(r, "peak_live_bytes")
		baseline = Decode.number(r, "baseline_peak_live_bytes")
		(note, bar) = match (value, baseline) {
			(Ok(now), Ok(base)) => {
				# The baseline tick stands at 60% of the track.
				width = if base > 0 {
					(now / base * 60).min(100)
				} else if now > 0 {
					100
				} else {
					0
				}
				over = now > base
				text = if now == base {
					"${Fmt.unit(now, "bytes")}, the same as the baseline"
				} else {
					"${Fmt.unit(now, "bytes")}, ${
						if over {
							"above"
						} else {
							"below"
						}
					} the ${Fmt.unit(base, "bytes")} baseline${
						if base > 0 {
							" (${Fmt.fixed(now / base, 2)}×)"
						} else {
							""
						}
					}"
				}
				(
					text,
					"<span class=\"chart-bullet-track\" aria-hidden=\"true\"><i class=\"${
						if over {
							"over"
						} else {
							""
						}
					}\" style=\"width:${Fmt.fixed(width, 1)}%\"></i><b></b></span>",
				)
			}
			(Ok(now), Err(_)) => ("${Fmt.unit(now, "bytes")}, no baseline recorded", "")
			_ => ("Peak live memory not recorded", "")
		}
		"<div class=\"chart-bullet\" style=\"padding-left:${(depth * 18).to_str()}px\"><span class=\"chart-bullet-name\">${Fmt.xml(name)}${
			if scope.is_empty() {
				""
			} else {
				" <small>${Fmt.xml(scope)}</small>"
			}
		}</span><span class=\"chart-bullet-note\">${Fmt.xml(note)}</span>${bar}</div>"
	}

	region : Decode.Row -> Str
	region = |r| DrawFuzz.region_bullet(r, 0)

	trace_swimlane : List(Decode.Row) -> Chart.Layout
	trace_swimlane = |events| {
		shown = events.take_first(60)
		if shown.is_empty() {
			return ChartFrame.none("No trace events were recorded.")
		}
		lane_of = |r| {
			name = Decode.text(r, "region_name")
			if name.is_empty() {
				"Global"
			} else {
				name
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
		key_of = |kind| if kind.contains("fail") or kind.contains("error") {
			{ label: "Failure", symbol: Cross, color: "var(--bad)" }
		} else if kind.contains("enter") or kind.contains("start") {
			{ label: "Region entered", symbol: Triangle, color: "var(--ok)" }
		} else if kind.contains("exit") or kind.contains("end") {
			{ label: "Region left", symbol: Square, color: "var(--c1)" }
		} else {
			{ label: "Event", symbol: Dot, color: "var(--c0)" }
		}
		dots = shown.map_with_index(
			|r, i| {
				kind = Decode.text(r, "event_kind")
				x = (i + 1).to_f64()
				y = 0 - (lanes.find_first_index(|lane| lane == lane_of(r)) ?? 0).to_f64()
				key = key_of(kind)
				{ key, mark: Sign(x, y, key.symbol, key.color), hit: { id: "", label: "Step ${Decode.text(r, "seq")} · ${lane_of(r)} · ${kind}: ${Decode.text(r, "name")}", x, y, reach: Near } }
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
	[("name", "decode"), ("scope_kind", "p50"), ("peak_live_bytes", "50"), ("baseline_peak_live_bytes", "100")],
	[("name", "decode"), ("scope_kind", "max"), ("peak_live_bytes", "150"), ("baseline_peak_live_bytes", "100")],
]

## Bars of different ratios have different lengths, and the scope of each row
## is named. They were all drawn full width.
expect {
	svgs = regions.map(DrawFuzz.region)
	svgs.map(|s| s.contains("width:30.0%")) == [True, False] and svgs.map(|s| s.contains("width:90.0%")) == [False, True] and svgs.map(|s| s.contains("median input")) == [True, False]
}

expect !DrawFuzz.region([("name", "decode"), ("peak_live_bytes", "50")]).contains("chart-bullet-track")

## A goal's marker is on the curve and can be selected; samples only read out.
expect {
	frame = DrawFuzz.coverage([[("elapsed_ms", "10"), ("cov_edges", "17")], [("elapsed_ms", "20"), ("cov_edges", "18")]], [[("name", "full"), ("first_elapsed_ms", "15"), ("witness_id", "9")]])
	frame.hits.map(|h| (h.id, h.y)) == [("9", 17), ("", 17), ("", 18)] and frame.y.whole
}

expect DrawFuzz.goals([[("name", "a"), ("hit_inputs", "0"), ("witness_id", "")]], "").about.contains("1 never reached")
