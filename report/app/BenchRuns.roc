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
		Ok(m) if zoomed => "The wall-time charts show ${BenchRuns.format_cell("ns", m.lo)} to ${BenchRuns.format_cell("ns", m.hi)}. ${Fmt.plural(m.outside, "run is", "runs are")} outside this range."
		_ => ""
	}

	## `in_sql` leads to every run of the case.
	view : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Elem(ctx) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, metrics, in_sql| {
		sent = data.map(|d| Decode.rows(d, "runs"))
		slowest = data.map(|d| Decode.rows(d, "slowest"))
		rows = data.map(BenchRuns.drawn)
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
										Engine.when(
											samples.map(|xs| xs.len() > 1),
											|| BenchRuns.histogram(data.lift().lift(), timing.lift().lift(), shown_range),
											|| Engine.text(""),
										),
									],
								)
							},
						),
					),
					|| Html.p("No single runs were recorded for this case.", "muted"),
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

	histogram : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Try(BenchRuns.Middle, [Nothing])) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	histogram = |data, timing, range| {
		shown = { data, timing, range }.Engine.Signal.map(|v| BenchRuns.binned(v.data, v.timing, v.range))
		Html.div(
			"",
			[
				Engine.element("h4", [Engine.test_id("bench-histogram-scope")], [Engine.text_s(shown.map2(timing, BenchRuns.histogram_scope))]),
				Html.p_s(data.map(BenchRuns.slow_words), [Engine.test_id("bench-slow-runs")]),
				Chart.view("bench-run-histogram", "Wall-time distribution", shown.map2(timing, BenchRuns.distribution), |_| []),
			],
		)
	}

	## The bars of the shown range, and the runs on either side of them.
	Binned : { bins : List(BenchRuns.Bin), log : Bool, below : U64, above : U64 }

	binned : Decode.Slice, Decode.Row, Try(BenchRuns.Middle, [Nothing]) -> BenchRuns.Binned
	binned = |data, timing, range| {
		part = if (range.is_ok()) "middle" else "all"
		stored = Decode.rows(data, "histogram").keep_if(|r| Decode.text(r, "part") == part)
		side = |key| if (range.is_ok()) Decode.uint(Decode.first(data, "middle"), key) else 0
		if stored.is_empty() {
			{ bins: BenchRuns.sample_bins(BenchRuns.drawn(data), timing), log: False, below: 0, above: 0 }
		} else {
			{
				bins: stored.map(|r| { lo: Decode.number(r, "lo") ?? 0, hi: Decode.number(r, "hi") ?? 0, count: Decode.uint(r, "count") }),
				log: stored.any(|r| Decode.text(r, "log") == "1"),
				below: side("below"),
				above: side("above"),
			}
		}
	}

	counted : BenchRuns.Binned -> U64
	counted = |b| b.bins.fold(0.U64, |n, bin| n + bin.count)

	## The bars and the runs beside them add up to all runs.
	histogram_scope : BenchRuns.Binned, Decode.Row -> Str
	histogram_scope = |b, timing| {
		inside = BenchRuns.counted(b)
		total = (inside + b.below + b.above).max(Decode.uint(timing, "n"))
		if inside == total {
			return "All ${Fmt.plural(inside, "run", "runs")} by wall time"
		}
		beside = [(b.below, "below"), (b.above, "above")].keep_if(|(n, _)| n > 0).map(|(n, where_)| "${Fmt.grouped(n)} ${where_}")
		rest = if beside.is_empty() {
			""
		} else {
			" · ${Str.join_with(beside, " and ")} this range"
		}
		"${Fmt.grouped(inside)} of ${Fmt.plural(total, "run", "runs")} by wall time${rest}"
	}

	## How often a slow run occurs, counted over all runs.
	slow_words : Decode.Slice -> Str
	slow_words = |data| {
		row = Decode.first(data, "middle")
		slow = Decode.uint(row, "over_twice")
		total = Decode.uint(row, "total")
		match Decode.number(row, "over_twice") {
			Err(_) => ""
			Ok(_) if total < 2 => ""
			Ok(_) if slow == 0 => "No run took more than twice the median."
			Ok(_) => "${Fmt.grouped(slow)} of ${Fmt.grouped(total)} runs (${Fmt.share(slow.to_f64() / total.to_f64())}) took more than twice the median."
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
			and BenchRuns.histogram_scope({ bins: [{ lo: 5, hi: 900, count: 9 }], log: False, below: 0, above: 0 }, timing) == "All 9 runs by wall time"
	}

	## One measurement across the runs in order. The dashed line is the
	## median.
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
		show_slowest = key == "ns" and range.is_err() and points.len() > 1
		# A label over a tight cluster of times would cover the adjacent runs.
		slowest_key = if show_slowest {
			[{ label: "Run ${Fmt.grouped(slowest.x.floor_to_u64_try() ?? 0)} · ${BenchRuns.format_cell(key, slowest.y)} (slowest)", symbol: Diamond, color: "var(--c1)" }]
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
			# The zoom is there to see small differences. Without it they look small.
			y: ChartFrame.axis(name.title, unit, if (key == "ns" and range.is_ok()) ys else ys.append(0)),
			marks: [RuleY(middle, "", "var(--muted)")].concat(parts.map(|part| Poly(part, ChartFrame.line("var(--c0)", 1.5)))).concat(current.map(|p| RuleX(p.x, "", "var(--ink)"))).concat(
				points.drop_if(|p| show_slowest and p.id == slowest.id).map(|p| Sign(p.x, p.y, if (points.len() > 60) Speck else Dot, "var(--c0)")),
			).concat(
				if (show_slowest) [Sign(slowest.x, slowest.y, Diamond, "var(--c1)")] else [],
			),
			hits: points.map(|p| { id: p.id, label: "Run ${p.id} · ${name.title} ${BenchRuns.format_cell(key, p.y)}", x: p.x, y: p.y, reach: Above }),
			selected: picked,
			# In the plot this text would lie on the runs, which are most dense here.
			keys: [{ label: "Median of all runs: ${BenchRuns.format_cell(key, middle)}", symbol: Dashed, color: "var(--muted)" }].concat(slowest_key),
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

	## Every power of ten from one run up, so a bar of one run can be read.
	tens : F64 -> List((F64, Str))
	tens = |most| [1.U64, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000].keep_if(|n| n.to_f64() <= most).map(|n| (n.to_f64(), Fmt.grouped(n)))

	distribution : BenchRuns.Binned, Decode.Row -> Chart.Layout
	distribution = |shown, timing| {
		bins = shown.bins
		total = BenchRuns.counted(shown)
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
		# One slow run among thousands would be a bar less than a pixel high.
		tall = filled.any(|bin| bin.count * 50 < peak)
		base = if (tall) 0.5 else 0
		room = peak.to_f64()
		# The value at a share of the plot above the foot of the bars, or below it.
		up = |share| if tall {
			base * F64.pow(room / base, share)
		} else {
			room * share
		}
		quartiles = lane("q1", "q3", up(-0.09), "var(--c1)", 6)
		interval = lane("ci_low", "ci_high", up(-0.2), "var(--c2)", 3)
		under = if quartiles.is_empty() and interval.is_empty() {
			base
		} else {
			up(-0.28)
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
			# The name of the median stands above the tallest bar.
			x: { ..ChartFrame.axis("Wall time", "ns", bins.map(|b| b.lo).concat(bins.map(|b| b.hi)).concat(middle)), log: shown.log },
			y: { ..ChartFrame.axis("Runs", "", [up(if (middle.is_empty()) 1.05 else 1.18), under]), whole: True, log: tall, pad: False, ticks: if (tall) At(BenchRuns.tens(room)) else Auto },
			marks: filled.map(|b| Span({ x0: b.lo, x1: b.hi, y0: base, y1: b.count.to_f64() }, "var(--c0)", 0.7)).concat(quartiles).concat(interval).concat(middle.map(|m| RuleX(m, "Median", "var(--ink)"))),
			hits: filled.map(
				|b| {
					id: "",
					label: "${Fmt.unit(b.lo, "ns")} to ${Fmt.unit(b.hi, "ns")} · ${Fmt.plural(b.count, "run", "runs")}",
					x: if (shown.log) F64.pow(b.lo * b.hi, 0.5) else (b.lo + b.hi) / 2,
					y: if (tall) F64.pow(base * b.count.to_f64(), 0.5) else b.count.to_f64() / 2,
					reach: Within({ x0: b.lo, x1: b.hi, y0: base, y1: room }),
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
	timing = [("n", "3"), ("min_val", "2"), ("max_val", "4"), ("median", "4"), ("q1", "2"), ("q3", "4"), ("ci_low", "2"), ("ci_high", "4")]
	r = BenchRuns.distribution(BenchRuns.binned([("runs", [[("ns", "2")], [("ns", "4")], [("ns", "4")]])], timing, Err(Nothing)), timing)
	r.hits.len() == 2 and r.hits.any(|h| h.label.contains("2 runs")) and r.keys.map(|k| k.label) == ["Runs", "Middle 50% of runs", "95% interval of the median"] and r.y.whole and !r.y.log
}

## The histogram follows the zoom. Its bars and the runs beside them add up to
## all runs, and one slow run among thousands has a bar that can be seen.
expect {
	bin = |part, log, lo, hi, count| [("part", part), ("log", log), ("lo", lo), ("hi", hi), ("count", count)]
	data = [
		("histogram", [bin("all", "1", "10", "20", "3990"), bin("all", "1", "20", "640", "9"), bin("all", "1", "640", "1280", "1"), bin("middle", "0", "12", "14", "3000"), bin("middle", "0", "14", "16", "800")]),
		("middle", [[("lo", "12"), ("hi", "15"), ("below", "90"), ("above", "110"), ("over_twice", "10"), ("total", "4000")]]),
	]
	timing = [("n", "4000"), ("median", "12")]
	whole = BenchRuns.binned(data, timing, Err(Nothing))
	close = BenchRuns.binned(data, timing, BenchRuns.middle_of(data))
	(all, zoomed) = (BenchRuns.distribution(whole, timing), BenchRuns.distribution(close, timing))
	laid = ChartFrame.draw(all, "", 600)
	smallest = |frame| frame.marks.fold(
		[],
		|hs, m| match m {
			Span(b, _, _) => hs.append(if (frame.y.log) (b.y1 / b.y0) else b.y1)
			_ => hs
		},
	)
	all.hits.map(|h| h.label) == ["10 ns to 20 ns · 3,990 runs", "20 ns to 640 ns · 9 runs", "640 ns to 1.3 µs · 1 run"]
		and all.x.log and all.y.log and smallest(all).all(|h| h >= 2)
		and laid.svg.contains("Runs (log scale)") and [">1<", ">10<", ">100<", ">1,000<"].all(|n| laid.svg.contains(n))
		and zoomed.hits.map(|h| h.label) == ["12 ns to 14 ns · 3,000 runs", "14 ns to 16 ns · 800 runs"]
		and !zoomed.x.log and !zoomed.y.log
		and BenchRuns.histogram_scope(whole, timing) == "All 4,000 runs by wall time"
		and BenchRuns.histogram_scope(close, timing) == "3,800 of 4,000 runs by wall time · 90 below and 110 above this range"
		and BenchRuns.slow_words(data) == "10 of 4,000 runs (${Fmt.share(0.0025)}) took more than twice the median."
}

## The name of the median lies on no bar, in both scales and also when the first
## bar is the tallest and the median stands in it.
expect {
	bars = |tail| {
		log: False,
		below: 0,
		above: 0,
		bins: [{ lo: 10, hi: 20, count: 3990 }, { lo: 20, hi: 30, count: tail }],
	}
	numbers = |text, name| text.split_on(" ${name}=\"").drop_first(1).keep_oks(|part| F64.from_str(part.split_on("\"").first() ?? ""))
	clear = |tail| {
		svg = ChartFrame.draw(BenchRuns.distribution(bars(tail), [("median", "12")]), "", 600).svg
		before = svg.split_on(">Median<").first() ?? ""
		foot = numbers(before.split_on("<text class=\"note\"").last() ?? "", "y").first() ?? 0
		tops = svg.split_on("<rect x=").drop_first(1).keep_if(|part| (part.split_on(">").first() ?? "").contains("var(--c0)")).keep_oks(|part| numbers(part, "y").first())
		foot > 0 and tops.len() == 2 and tops.all(|top| top >= foot + 2)
	}
	clear(3000) and clear(1)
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
	lines(whole) == [5] and whole.y.include.contains(0) and !zoomed.y.include.contains(0) and notes(whole).is_empty()
		and whole.keys.map(|k| k.label) == ["Median of all runs: 6 ns", "Run 2 · 900 ns (slowest)"]
		and whole.keys.last().map_ok(|k| k.symbol) == Ok(Diamond)
		and whole.marks.contains(Sign(2, 900, Diamond, "var(--c1)"))
		and lines(zoomed) == [2, 2] and notes(zoomed).is_empty() and zoomed.hits.len() == 4
		and zoomed.keys.map(|k| k.label) == ["Median of all runs: 6 ns"]
		and BenchRuns.zoom_words(middle, True) == "The wall-time charts show 5 ns to 7 ns. 921 runs are outside this range."
		and BenchRuns.zoom_words(middle, False).is_empty()
		and BenchRuns.middle_of([("middle", [[("lo", "5"), ("hi", "7"), ("below", "0"), ("above", "0")]])]).is_err() and BenchRuns.middle_of([]).is_err()
		and BenchRuns.sample_words(rows, timing).contains("counts all runs") and BenchRuns.sample_words(rows, [("n", "5")]).is_empty()
}
