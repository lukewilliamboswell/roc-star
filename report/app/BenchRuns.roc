import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import ChartFrame
import Decode
import DrawFlame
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

	Middle : { lo : F64, hi : F64, outside : U64 }

	## The middle 95% of all runs, when any run is outside it.
	middle_of : Decode.Slice -> Try(BenchRuns.Middle, [Nothing])
	middle_of = |data| {
		row = Decode.first(data, "middle")
		outside = Decode.uint(row, "below") + Decode.uint(row, "above")
		match (Decode.number(row, "lo"), Decode.number(row, "hi")) {
			(Ok(lo), Ok(hi)) if outside > 0 => Ok({ lo, hi, outside })
			_ => Err(Nothing)
		}
	}

	zoom_words : Try(BenchRuns.Middle, [Nothing]), Bool -> Str
	zoom_words = |middle, zoomed| match middle {
		Ok(m) if zoomed => "The wall-time chart shows ${BenchRuns.format_cell("ns", m.lo)} to ${BenchRuns.format_cell("ns", m.hi)}. ${Fmt.plural(m.outside, "run is", "runs are")} outside this range."
		_ => ""
	}

	## `in_sql` leads to every run of the case.
	view : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Elem(ctx) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, metrics, in_sql| {
		sent = data.map(|d| Decode.rows(d, "runs"))
		slowest = data.map(|d| Decode.rows(d, "slowest"))
		rows = data.map(BenchRuns.drawn)
		all_bins = data.map(|d| Decode.rows(d, "histogram"))
		timing = metrics.map(|rs| rs.find_first(|r| Decode.text(r, "metric") == "ns") ?? [])
		Html.div(
			"suite-lenses",
			[
				Engine.when(
					rows.map(|xs| !xs.is_empty()),
					|| Engine.state(
						"",
						|cursor| Engine.state(
							False,
							|zoom| {
								samples = rows.lift().lift()
								middle = data.map(BenchRuns.middle_of).lift().lift()
								picked = cursor.lift()
								shown_range = middle.map2(zoom.signal(), |m, on| if (on) m else Err(Nothing))
								Html.div(
									"suite-lenses",
									[
										Engine.element("h4", [Engine.test_id("bench-runs-shown")], [Engine.text_s({ sent: sent.lift().lift(), slowest: slowest.lift().lift(), timing: timing.lift().lift() }.Engine.Signal.map(|v| BenchRuns.scope(v.sent, v.slowest, v.timing)))]),
										Html.div(
											"",
											[
												Html.p("Point at a run, or move to it with the arrow keys, to follow it in every chart.", "muted"),
												Html.p_s({ sent: sent.lift().lift(), timing: timing.lift().lift() }.Engine.Signal.map(|v| BenchRuns.sample_words(v.sent, v.timing)), [Engine.class("muted"), Engine.test_id("bench-sample-note")]),
											],
										),
										Engine.when(
											middle.map(|m| m.is_ok()),
											|| Html.div(
												"toolbar",
												[
													DrawFlame.toggle("Zoom to middle 95%", "chip", zoom.signal(), Engine.const(False), zoom.update(|on| !on)),
													Html.p_s(middle.map2(zoom.signal(), BenchRuns.zoom_words), [Engine.class("muted"), Engine.test_id("bench-zoom")]),
												],
											),
											|| Engine.text(""),
										),
										Html.div("", BenchRuns.columns.map(|(key, label)| BenchRuns.strip(samples, metrics.lift().lift(), shown_range, key, label, picked))),
										Html.p_s(
											samples.map2(
												picked.signal(),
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
											[Engine.class("chart-readout"), Engine.test_id("bench-run-readout")],
										),
										Engine.when(
											slowest.lift().lift().map(|xs| !xs.is_empty()),
											|| Html.div(
												"",
												[
													Engine.element("h4", [], [Engine.text("Slowest runs")]),
													Html.div(
														"bench-case-list",
														[
															Engine.each(
																slowest.lift().lift().map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "run_idx"))),
																|row| {
																	id = row.field(|r| Decode.text(r, "run_idx"))
																	Engine.element(
																		"button",
																		[
																			Engine.attr("type", "button"),
																			Engine.attr_s("aria-pressed", id.map2(picked.signal().lift_row(), |own, now| if (own == now) "true" else "false")),
																			# It may be far outside the zoomed range.
																			Engine.on_click(picked.lift_row().set_value_by(id, |_, own, _| own).also(zoom.lift_row().update(|_| False))),
																		],
																		[Engine.text_s(id.map2(row.field(|r| Decode.number(r, "ns").map_ok(|n| BenchRuns.format_cell("ns", n)) ?? "—"), |own, time| "Run ${Fmt.grouped(U64.from_str(own) ?? 0)} · ${time}"))],
																	)
																},
															),
														],
													),
												],
											),
											|| Engine.text(""),
										),
									],
								)
							},
						),
					),
					|| Html.p("No single runs were recorded for this case.", "muted"),
				),
				Engine.when(
					rows.map(|xs| xs.len() > 1),
					|| Html.div(
						"",
						[
							Engine.element("h4", [Engine.test_id("bench-histogram-scope")], [Engine.text_s({ rows, all_bins, timing }.Engine.Signal.map(|r| BenchRuns.histogram_scope(r.rows, r.all_bins, r.timing)))]),
							Chart.view("bench-run-histogram", "Wall-time distribution", { rows, all_bins, timing }.Engine.Signal.map(|r| BenchRuns.distribution(r.rows, r.all_bins, r.timing)), |_| []),
						],
					),
					|| Engine.text(""),
				),
				in_sql,
				ReportTable.named(
					Titled("Runs in order, as drawn above"),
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

	## The sampled runs, and the slowest of all runs between them: a fixed step
	## from run to run can miss the one that matters.
	drawn : Decode.Slice -> List(Decode.Row)
	drawn = |d| {
		sampled = Decode.rows(d, "runs")
		seen = Set.from_list(sampled.map(|r| Decode.text(r, "run_idx")))
		missed = Decode.rows(d, "slowest").drop_if(|r| seen.contains(Decode.text(r, "run_idx")))
		if missed.is_empty() {
			sampled
		} else {
			sampled.concat(missed).sort_with(
				|a, b| {
					(x, y) = (Decode.uint(a, "run_idx"), Decode.uint(b, "run_idx"))
					if x < y {
						Before
					} else if x > y {
						After
					} else {
						Same
					}
				},
			)
		}
	}

	## Which runs the charts and the table show.
	scope : List(Decode.Row), List(Decode.Row), Decode.Row -> Str
	scope = |sampled, slowest, timing| {
		total = Decode.uint(timing, "n")
		if total <= sampled.len() {
			return "All ${Fmt.plural(sampled.len(), "run", "runs")} shown"
		}
		at = |i| Decode.uint(sampled.get(i) ?? [], "run_idx")
		stride = at(1).max(at(0)) - at(0)
		also = if slowest.is_empty() {
			""
		} else if slowest.len() == 1 {
			" and the slowest"
		} else {
			" and the ${slowest.len().to_str()} slowest"
		}
		count = BenchRuns.drawn([("runs", sampled), ("slowest", slowest)]).len()
		"Every ${Fmt.ordinal(stride)} run${also} shown · ${Fmt.grouped(count)} of ${Fmt.grouped(total)}"
	}

	## The slowest runs are in the trace on purpose, so it says nothing about how
	## often a time occurs.
	sample_words : List(Decode.Row), Decode.Row -> Str
	sample_words = |sampled, timing| if Decode.uint(timing, "n") <= sampled.len() {
		""
	} else {
		"The slowest runs are included on purpose. To see how often a time occurs, use the distribution below, which counts all runs."
	}

	histogram_scope : List(Decode.Row), List(Decode.Row), Decode.Row -> Str
	histogram_scope = |rows, bins, timing| {
		binned = bins.fold(0.U64, |count, bin| count + Decode.uint(bin, "count"))
		total = Decode.uint(timing, "n")
		if binned > 0 {
			"All ${Fmt.plural(binned, "run", "runs")} by wall time"
		} else if total > rows.len() {
			"${Fmt.grouped(rows.len())} of ${Fmt.grouped(total)} runs by wall time"
		} else {
			"All ${Fmt.plural(rows.len(), "run", "runs")} by wall time"
		}
	}

	## A slow run between two sampled ones is in the chart, and the heading
	## says that the rest is a sample.
	expect {
		run = |i, ns| [("run_idx", i), ("ns", ns)]
		sampled = [run("0", "5"), run("3", "5"), run("6", "5")]
		slow = [run("4", "900"), run("6", "5")]
		timing = [("n", "9"), ("median", "4")]
		rows = BenchRuns.drawn([("runs", sampled), ("slowest", slow)])
		frame = BenchRuns.strip_layout("ns", "Wall time (ns)", rows, timing, Err(Nothing), "")
		rows.map(|r| Decode.text(r, "run_idx")) == ["0", "3", "4", "6"]
			and frame.hits.any(|h| h.label.starts_with("Run 4 ") and h.y == 900)
			and frame.about.contains("median 4 ns")
			and BenchRuns.scope(sampled, slow, timing) == "Every 3rd run and the 2 slowest shown · 4 of 9"
			and BenchRuns.scope(sampled, [], [("n", "3")]) == "All 3 runs shown"
			and BenchRuns.histogram_scope(sampled, [[("count", "9")]], timing) == "All 9 runs by wall time"
	}

	## One measurement across the runs in order. The dashed line is the
	## median, and the axis spans what was measured, so drift is visible.
	strip_layout : Str, Str, List(Decode.Row), Decode.Row, Try(BenchRuns.Middle, [Nothing]), Str -> Chart.Layout
	strip_layout = |key, label, rs, summary, range, picked| {
		recorded = rs.fold(
			[],
			|acc, r| match (Decode.number(r, "run_idx"), Decode.number(r, key)) {
				(Ok(x), Ok(y)) => acc.append({ id: Decode.text(r, "run_idx"), x, y })
				_ => acc
			},
		)
		if recorded.is_empty() {
			return ChartFrame.none("Not recorded.")
		}
		within = |y| match range {
			Ok(m) if key == "ns" => y >= m.lo and y <= m.hi
			_ => True
		}
		points = recorded.keep_if(|p| within(p.y))
		if points.is_empty() {
			return ChartFrame.none("None of the runs drawn here is in this range.")
		}
		# A run outside the range breaks the line, so that no line crosses it.
		parts = recorded.fold(
			[[]],
			|out, p| if within(p.y) {
				out.drop_last(1).append((out.last() ?? []).append((p.x, p.y)))
			} else if (out.last() ?? []).is_empty() {
				out
			} else {
				out.append([])
			},
		).keep_if(|part| part.len() > 1)
		slowest = points.fold(points.first() ?? { id: "", x: 0, y: 0 }, |top, p| if (p.y > top.y) p else top)
		named_point = if key == "ns" and range.is_err() and points.len() > 1 {
			[Note(slowest.x, slowest.y, "Run ${Fmt.grouped(slowest.x.floor_to_u64_try() ?? 0)}: ${BenchRuns.format_cell(key, slowest.y)}", "var(--ink)")]
		} else {
			[]
		}
		ys = points.map(|p| p.y)
		# The recorded median is that of every run, drawn or not.
		middle = Decode.number(summary, "median") ?? Stats.median(ys)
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
			marks: [RuleY(middle, "", "var(--muted)")].concat(parts.map(|part| Poly(part, ChartFrame.line("var(--c0)", 1.5)))).concat(named_point).concat(current.map(|p| RuleX(p.x, "", "var(--ink)"))).concat(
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
			# In the plot this text would lie on the runs, which are most dense here.
			keys: [{ label: "Median of all runs: ${BenchRuns.format_cell(key, middle)}", symbol: Dashed, color: "var(--muted)" }],
		}
	}

	strip : Signal(ctx, List(Decode.Row)), Signal(ctx, List(Decode.Row)), Signal(ctx, Try(BenchRuns.Middle, [Nothing])), Str, Str, Engine.State(ctx, Str) -> Elem(ctx)
	strip = |rows, metrics, range, key, label, cursor| Engine.when(
		rows.map(|rs| rs.any(|r| !Decode.text(r, key).is_empty())),
		|| ChartFrame.linked("bench-run-${key}", Chart.unit_of(label).title, { rows, metrics, range, picked: cursor.signal() }.Engine.Signal.map(|v| BenchRuns.strip_layout(key, label, v.rows, v.metrics.find_first(|r| Decode.text(r, "metric") == key) ?? [], v.range, v.picked)), cursor),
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

## The zoom comes from all runs, says how many it leaves out, and draws no line
## across a run that it leaves out. The whole range names the slowest run.
expect {
	run = |i, ns| [("run_idx", i), ("ns", ns)]
	rows = [run("0", "5"), run("1", "6"), run("2", "900"), run("3", "5"), run("4", "7")]
	timing = [("n", "36844"), ("median", "6")]
	middle = BenchRuns.middle_of([("middle", [[("lo", "5"), ("hi", "7"), ("below", "0"), ("above", "921")]])])
	drawn = |range| BenchRuns.strip_layout("ns", "Wall time (ns)", rows, timing, range, "")
	lines = |frame| frame.marks.fold(
		[],
		|out, m| match m {
			Poly(ps, _) => out.append(ps.len())
			_ => out
		},
	)
	notes = |frame| frame.marks.fold(
		[],
		|out, m| match m {
			Note(_, _, text, _) => out.append(text)
			_ => out
		},
	)
	whole = drawn(Err(Nothing))
	zoomed = drawn(middle)
	lines(whole) == [5] and notes(whole) == ["Run 2: 900 ns"] and whole.keys.map(|k| k.label) == ["Median of all runs: 6 ns"]
		and lines(zoomed) == [2, 2] and notes(zoomed).is_empty() and zoomed.hits.len() == 4
		and BenchRuns.zoom_words(middle, True) == "The wall-time chart shows 5 ns to 7 ns. 921 runs are outside this range."
		and BenchRuns.zoom_words(middle, False).is_empty()
		and BenchRuns.middle_of([("middle", [[("lo", "5"), ("hi", "7"), ("below", "0"), ("above", "0")]])]).is_err() and BenchRuns.middle_of([]).is_err()
		and BenchRuns.sample_words(rows, timing).contains("counts all runs") and BenchRuns.sample_words(rows, [("n", "5")]).is_empty()
}
