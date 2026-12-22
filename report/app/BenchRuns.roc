import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import ChartFrame
import Decode
import Fmt
import ReportTable
import SliceUi
import Stats

BenchRuns := [].{
	columns = [("ns", "Wall time (ns)"), ("instructions", "Retired instructions"), ("ipc", "Instructions per cycle"), ("effective_ghz", "Effective frequency (GHz)")]

	format_cell : Str, F64 -> Str
	format_cell = |key, v| match key {
		"ns" => Fmt.unit(v, "ns")
		"instructions" | "cycles" => Fmt.compact(v)
		"ipc" | "effective_ghz" => Fmt.fixed(v, 2)
		_ => Fmt.compact(v)
	}

	view : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, metrics| {
		rows = data.map(|d| Decode.rows(d, "runs"))
		all_bins = data.map(|d| Decode.rows(d, "histogram"))
		timing = metrics.map(|rs| rs.find_first(|r| Decode.text(r, "metric") == "ns") ?? [])
		Html.div(
			"suite-lenses",
			[
				Engine.when(
					rows.map(|xs| !xs.is_empty()),
					|| Engine.state(
						"",
						|cursor| {
							samples = rows.lift()
							Html.div(
								"suite-lenses",
								[
									Html.p("Point at a run, or move to it with the arrow keys, to follow it in every chart. The dashed line is the median.", "muted"),
									Html.div("", BenchRuns.columns.map(|(key, label)| BenchRuns.strip(samples, key, label, cursor))),
									Html.p_s(
										samples.map2(
											cursor.signal(),
											|rs, i| {
												row = rs.find_first(|r| Decode.text(r, "run_idx") == i) ?? []
												if row.is_empty() {
													""
												} else {
													values = BenchRuns.columns.fold(
														[],
														|out, (key, label)| match Decode.number(row, key) {
															Ok(n) => out.append("${label} ${BenchRuns.format_cell(key, n)}")
															Err(_) => out
														},
													)
													"Run ${i} · ${Str.join_with(values, " · ")}"
												}
											},
										),
										[Engine.class("chart-readout")],
									),
								],
							)
						},
					),
					|| Html.p("No single runs were recorded for this case.", "muted"),
				),
				Engine.when(
					rows.map(|xs| xs.len() > 1),
					|| Html.div(
						"",
						[
							Chart.view("bench-run-histogram", "Wall-time distribution", { rows, all_bins, timing }.Engine.Signal.map(|r| BenchRuns.distribution(r.rows, r.all_bins, r.timing)), |_| []),
							Html.p_s(
								{ rows, all_bins, timing }.Engine.Signal.map(
									|r| {
										total = Decode.uint(r.timing, "n")
										binned = r.all_bins.fold(0.U64, |count, bin| count + Decode.uint(bin, "count"))
										source = if binned > 0 {
											"Histogram of all ${Fmt.grouped(binned)} measured runs."
										} else if total > r.rows.len() {
											"Histogram of ${Fmt.grouped(r.rows.len())} displayed runs from ${Fmt.grouped(total)} runs."
										} else {
											"Histogram of ${Fmt.grouped(r.rows.len())} measured runs."
										}
										"${source}"
									},
								),
								[Engine.class("muted")],
							),
						],
					),
					|| Engine.text(""),
				),
				Html.p_s(
					rows.map2(
						timing,
						|rs, t| {
							total = Decode.uint(t, "n")
							if total > rs.len() and !rs.is_empty() {
								stride = (total + rs.len() - 1) // rs.len()
								"Showing every ${Fmt.ordinal(stride)} run: ${Fmt.grouped(rs.len())} of ${Fmt.grouped(total)} recorded runs."
							} else {
								""
							}
						},
					),
					[Engine.class("muted")],
				),
				ReportTable.named(
					Titled("Runs in order"),
					[col("run_idx", "Run"), col("ns_fmt", "Wall time"), col("insns_fmt", "Instructions"), col("cycles_fmt", "Cycles"), col("ipc_fmt", "IPC"), col("ghz_fmt", "GHz")],
					rows.map(
						|rs| rs.map(
							|r| {
								fmt = |k| match Decode.number(r, k) {
									Ok(n) => BenchRuns.format_cell(k, n)
									Err(_) => "—"
								}
								r.concat([
									("ns_fmt", fmt("ns")),
									("insns_fmt", fmt("instructions")),
									("cycles_fmt", fmt("cycles")),
									("ipc_fmt", fmt("ipc")),
									("ghz_fmt", fmt("effective_ghz")),
								])
							},
						),
					),
				),
			],
		)
	}

	## One measurement across the runs in order. The dashed line is the
	## median, and the axis spans what was measured, so drift is visible.
	strip_layout : Str, Str, List(Decode.Row), Str -> Chart.Layout
	strip_layout = |key, label, rs, picked| {
		points = rs.fold(
			[],
			|acc, r| match (Decode.number(r, "run_idx"), Decode.number(r, key)) {
				(Ok(x), Ok(y)) => acc.append({ id: Decode.text(r, "run_idx"), x, y })
				_ => acc
			},
		)
		if points.is_empty() {
			return ChartFrame.none("Not recorded.")
		}
		ys = points.map(|p| p.y)
		middle = Stats.median(ys)
		name = Chart.unit_of(label)
		unit = if key == "ns" {
			"ns"
		} else {
			name.unit
		}
		current = points.keep_if(|p| p.id == picked)
		{
			..ChartFrame.blank,
			about: "${Fmt.plural(points.len(), "run", "runs")}, median ${BenchRuns.format_cell(key, middle)}, from ${BenchRuns.format_cell(key, Stats.min(ys))} to ${BenchRuns.format_cell(key, Stats.max(ys))}.",
			height: 90,
			x: { ..ChartFrame.axis("Run", "", points.map(|p| p.x)), whole: True },
			y: ChartFrame.axis(name.title, unit, ys),
			marks: [RuleY(middle, "", "var(--muted)"), Poly(points.map(|p| (p.x, p.y)), ChartFrame.line("var(--c0)", 1.5))].concat(current.map(|p| RuleX(p.x, "", "var(--ink)"))).concat(
				points.map(
					|p| Sign(
						p.x,
						p.y,
						if points.len() > 60 {
							Speck
						} else {
							Dot
						},
						"var(--c0)",
					),
				),
			),
			hits: points.map(|p| { id: p.id, label: "Run ${p.id} · ${name.title} ${BenchRuns.format_cell(key, p.y)}", x: p.x, y: p.y, reach: Above }),
			selected: picked,
		}
	}

	strip : Signal(ctx, List(Decode.Row)), Str, Str, Engine.State(ctx, Str) -> Elem(ctx)
	strip = |rows, key, label, cursor| Engine.when(
		rows.map(|rs| rs.any(|r| !Decode.text(r, key).is_empty())),
		|| ChartFrame.linked("bench-run-${key}", Chart.unit_of(label).title, rows.map2(cursor.signal(), |rs, picked| BenchRuns.strip_layout(key, label, rs, picked)), cursor),
		|| Engine.text(""),
	)

	Bin : { lo : F64, hi : F64, count : U64 }

	sample_bins : List(Decode.Row), Decode.Row -> List(BenchRuns.Bin)
	sample_bins = |samples, timing| {
		values = samples.fold(
			[],
			|xs, r| match Decode.number(r, "ns") {
				Ok(n) => xs.append(n)
				Err(_) => xs
			},
		)
		lo = Stats.min(values).min(Decode.number(timing, "min_val") ?? Stats.min(values))
		hi = Stats.max(values).max(Decode.number(timing, "max_val") ?? Stats.max(values))
		bins = 12.U64
		counts = values.fold(
			Dict.empty(),
			|hist, v| {
				i = Chart.bin(lo, hi, v, bins)
				hist.insert(i, (hist.get(i) ?? 0.U64) + 1)
			},
		)
		width = (hi - lo) / bins.to_f64()
		(0.U64).until(bins).map(|i| { lo: lo + i.to_f64() * width, hi: lo + (i + 1).to_f64() * width, count: counts.get(i) ?? 0 }).collect()
	}

	distribution : List(Decode.Row), List(Decode.Row), Decode.Row -> Chart.Layout
	distribution = |samples, stored, timing| {
		bins = if stored.is_empty() {
			BenchRuns.sample_bins(samples, timing)
		} else {
			stored.map(|r| { lo: Decode.number(r, "lo") ?? 0, hi: Decode.number(r, "hi") ?? 0, count: Decode.uint(r, "count") })
		}
		total = bins.fold(0.U64, |n, bin| n + bin.count)
		if total < 2 {
			return ChartFrame.none("One run cannot show how much the time varies.")
		}
		filled = bins.keep_if(|bin| bin.count > 0)
		peak = filled.fold(1.U64, |n, bin| n.max(bin.count))
		known = |key| match Decode.number(timing, key) {
			Ok(v) => [v]
			Err(_) => []
		}
		middle = known("median")
		# The two intervals stand in their own lanes under the bars.
		lane = |low, high, y, color, width| match (known(low), known(high)) {
			([lo], [hi]) => [Poly([(lo, y), (hi, y)], ChartFrame.line(color, width))]
			_ => []
		}
		room = peak.to_f64()
		quartiles = lane("q1", "q3", 0 - room * 0.09, "var(--c1)", 6)
		interval = lane("ci_low", "ci_high", 0 - room * 0.2, "var(--c2)", 3)
		under = if quartiles.is_empty() and interval.is_empty() {
			0
		} else {
			0 - room * 0.28
		}
		{
			..ChartFrame.blank,
			about: "${Fmt.plural(total, "run", "runs")}${
				match middle {
					[m] => ", median ${Fmt.unit(m, "ns")}"
					_ => ""
				}
			}.",
			height: 190,
			x: ChartFrame.axis("Wall time", "ns", bins.map(|b| b.lo).concat(bins.map(|b| b.hi)).concat(middle)),
			y: { ..ChartFrame.counts("Runs", [room * 1.05, under]), pad: False },
			marks: filled.map(|b| Span({ x0: b.lo, x1: b.hi, y0: 0, y1: b.count.to_f64() }, "var(--c0)", 0.7)).concat(quartiles).concat(interval).concat(middle.map(|m| RuleX(m, "Median", "var(--ink)"))),
			hits: filled.map(
				|b| {
					id: "",
					label: "${Fmt.unit(b.lo, "ns")} to ${Fmt.unit(b.hi, "ns")} · ${Fmt.plural(b.count, "run", "runs")}",
					x: (b.lo + b.hi) / 2,
					y: b.count.to_f64() / 2,
					reach: Within({ x0: b.lo, x1: b.hi, y0: 0, y1: room }),
				},
			),
			keys: [{ label: "Runs", symbol: Fill, color: "var(--c0)" }]
				.concat(
					if quartiles.is_empty() {
						[]
					} else {
						[{ label: "Middle 50% of runs", symbol: Line, color: "var(--c1)" }]
					},
				)
				.concat(
					if interval.is_empty() {
						[]
					} else {
						[{ label: "95% interval of the median", symbol: Line, color: "var(--c2)" }]
					},
				),
		}
	}
}

col : Str, Str -> ReportTable.Column
col = ReportTable.column

expect {
	r = BenchRuns.distribution(
		[[("ns", "2")], [("ns", "4")], [("ns", "4")]],
		[],
		[("min_val", "2"), ("max_val", "4"), ("median", "4"), ("q1", "2"), ("q3", "4"), ("ci_low", "2"), ("ci_high", "4")],
	)
	r.hits.len() == 2 and r.hits.any(|h| h.label.contains("2 runs")) and r.keys.map(|k| k.label) == ["Runs", "Middle 50% of runs", "95% interval of the median"] and r.y.whole
}

expect {
	d = BenchRuns.distribution(
		[[("ns", "3")], [("ns", "4")]],
		[[("bin", "0"), ("lo", "2"), ("hi", "5"), ("count", "4000")]],
		[("median", "3")],
	)
	d.hits.len() == 1 and d.hits.any(|h| h.label.contains("4,000 runs"))
}
