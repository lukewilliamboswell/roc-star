import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import BenchPlots
import BenchRuns
import Chart
import Decode
import DrawFlame
import Fmt
import GrowthLimit
import CheckPage
import Outcome
import ReportTable
import Route
import SliceUi
import SourcePane
import SqlView
import Stats

BenchSuiteView := [].{
	col = ReportTable.column
	workload_lenses = ["Scaling", "Where time goes", "Memory", "Measurement health"]
	scenario_lenses = ["Summary & memory", "Measurement health", "Where time goes"]
	series_choices = [("cpu", "CPU"), ("alloc_bytes", "Requested bytes"), ("allocs", "Allocation calls")]

	## `of` is the check these were chosen for. They mean nothing for another.
	Settings : { of : Str, lens : Str, metric : Str, scale : Chart.Scale, slice : (Str, Str), series : Str }

	case_x : Decode.Row -> F64
	case_x = |r| Decode.number(r, "x_value") ?? (Decode.number(r, "size_value") ?? 0)

	default_case : List(Decode.Row) -> Decode.Row
	default_case = |cases| {
		measured = cases.keep_if(|r| Decode.uint(r, "probe_seq") == 0 and Decode.text(r, "failed_reason").is_empty())
		best_measured = measured.fold(
			[],
			|best, r| if best.is_empty() or BenchSuiteView.case_x(r) >= BenchSuiteView.case_x(best) {
				r
			} else {
				best
			},
		)
		if !best_measured.is_empty() {
			best_measured
		} else {
			non_failed = cases.keep_if(|r| Decode.text(r, "failed_reason").is_empty())
			non_failed.last() ?? (cases.first() ?? [])
		}
	}

	selected_case : Signal(ctx, List(Decode.Row)), Engine.Cell(st, Str) -> Signal(ctx, Decode.Row)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	selected_case = |cases, active| cases.map2(active.signal(), |rs, id| rs.find_first(|r| Decode.text(r, "case_id") == id) ?? BenchSuiteView.default_case(rs))

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), Engine.Cell(st, SqlView.State), CheckPage.Kept(st), Elem(ctx) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, base, token, active, compare, focus, sql, kept, probe| {
		cases = data.map(|d| Decode.rows(d, "cases"))
		selected = BenchSuiteView.selected_case(cases, active)
		case_metrics = SliceUi.selected_rows(data, selected, "metrics", "case_id")
		is_scenario = data.map(|d| Decode.text(Decode.first(d, "target"), "kind") == "bench_scenario")
		settings : BenchSuiteView.Settings
		settings = { of: "", lens: "Scaling", metric: "", scale: NormalizedPerX, slice: ("", ""), series: "cpu" }
		analysis = Engine.state(
			settings,
			|controls| {
				d = data.lift()
				own = controls.signal().map2(
					d.map(Decode.subject),
					|s, id| if s.of == id {
						s
					} else {
						{ ..settings, of: id }
					},
				)
				case_ = selected.lift()
				metric_rows = case_metrics.lift()
				all_cases = cases.lift()
				path = base.lift()
				key = token.lift()
				scenario = is_scenario.lift()
				params = d.map(|v| Decode.rows(v, "params"))
				axes = params.map(BenchPlots.param_axes)
				lenses = scenario.map(
					|fixed| if fixed {
						BenchSuiteView.scenario_lenses
					} else {
						BenchSuiteView.workload_lenses
					},
				)
				lens = lenses.map2(
					own,
					|known, s| if known.contains(s.lens) {
						s.lens
					} else {
						known.first() ?? "Scaling"
					},
				)
				keys = d.map(|doc| unique(Decode.rows(doc, "metrics").map(|r| Decode.text(r, "metric"))))
				metric = { keys, data: d, wanted: own.map(|s| s.metric) }.Engine.Signal.map(
					|v| {
						headline = Decode.text(Decode.first(v.data, "run_meta"), "headline_metric")
						# The cost that the top of the page is about comes first.
						[v.wanted, BenchSuiteView.over_limit(v.data), headline, "instructions", "ns"].find_first(|name| v.keys.contains(name)) ?? (v.keys.first() ?? "")
					},
				)
				plot_controls = Html.select(
					Engine.const("Metric"),
					metric,
					keys.map(|xs| Engine.Rows.distinct(xs, |v| v)),
					{ key: |v| v, label: friendly },
					[],
					controls.set_value_by(
						own,
						|_, s, event| match event {
							Chose(wanted) => { ..s, metric: wanted }
							NotOffered => s
						},
					),
				)
				series = own.map(|s| s.series)
				series_control = choice_group("Cost by", BenchSuiteView.series_choices.map(|(id, label)| DrawFlame.toggle(label, "", series.map(|now| now == id), Engine.const(False), controls.update_by(own, |_, s| { ..s, series: id }))))
				allowed = params.map2(
					own,
					|rows, s| if s.slice.0.is_empty() {
						[]
					} else {
						BenchPlots.cases_for(rows, s.slice)
					},
				)
				chosen = case_.map(|r| Decode.text(r, "case_id"))
				gaps = { data: d, metric, scale: own.map(|s| s.scale), allowed }.Engine.Signal.map(|v| BenchPlots.gaps(v.data, v.metric, v.scale, v.allowed))
				Html.section(
					"Benchmark analysis",
					"suite-lenses suite-benchmark",
					[
						Html.div(
							"bench-lens-bar",
							[
								Html.div(
									"tabs",
									["Summary & memory", "Scaling", "Where time goes", "Memory", "Measurement health"].map(
										|name| Engine.when(
											lenses.map(|known| known.contains(name)),
											|| DrawFlame.toggle(name, "tab", lens.map(|now| now == name), Engine.const(False), controls.update_by(own, |_, s| { ..s, lens: name })),
											|| Engine.text(""),
										),
									),
								),
								# With one parameter the list beside the chart has every case.
								Engine.when(
									lens.map2(axes, |now, known| now != "Scaling" or known.len() >= 2),
									|| Html.div(
										"toolbar",
										[
											Html.span_s(Engine.const("Case"), [Engine.class("muted")]),
											Html.select(
												Engine.const("Selected case"),
												case_,
												all_cases.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "case_id"))),
												{ key: |r| Decode.text(r, "case_id"), label: BenchPlots.case_label },
												[Engine.test_id("bench-case-select")],
												Engine.handle(
													|event| match event {
														Chose(r) => [active.set(Decode.text(r, "case_id"))]
														NotOffered => []
													},
												),
											),
										],
									),
									|| Engine.text(""),
								),
							],
						),
						Engine.switch(
							lens,
							["Scaling", "Summary & memory", "Where time goes", "Memory", "Measurement health"],
							|mode| match mode {
								"Where time goes" => Html.div(
									"suite-lenses",
									[
										Html.div(
											"suite-panel",
											[
												Html.div("bench-section-head", [Html.h3("Cost by call stack", ""), series_control]),
												Html.p_s(case_.map(BenchSuiteView.stack_note), [Engine.class("check-note"), Engine.test_id("bench-stacks")]),
												BenchSuiteView.flame_graph(path, key, all_cases, case_, scenario, series, compare, focus),
											],
										),
										Html.div("suite-panel", [BenchSuiteView.functions(d, series, chosen, active, focus, case_, allowed)]),
										BenchSuiteView.source(d, path, key, case_, focus, Cpu),
									],
								)
								"Memory" => Html.div(
									"suite-lenses",
									[
										Html.div("suite-panel", [BenchSuiteView.allocations(d, case_, metric_rows, focus)]),
										BenchSuiteView.source(d, path, key, case_, focus, Memory),
									],
								)
								"Measurement health" => Html.div(
									"suite-panel",
									[
										Html.h3("Run-by-run measurement health", ""),
										BenchSuiteView.trust(d, case_, metric_rows),
										BenchSuiteView.runs(path, key, case_, metric_rows, sql),
									],
								)
								"Summary & memory" => BenchSuiteView.scenario_summary(metric_rows)
								_ => Html.div(
									"bench-split-main",
									[
										Html.div(
											"suite-panel bench-growth",
											[
												Html.div(
													"bench-section-head",
													[
														Html.div(
															"bench-verdict",
															[
																Html.p_s(d.map2(metric, BenchSuiteView.growth_line), [Engine.test_id("bench-fit")]),
																Engine.when(d.map2(metric, |doc, name| !BenchSuiteView.limit_line(doc, name).is_empty()), || Engine.element("p", [Engine.test_id("bench-limit")], [CheckPage.rich(d.map2(metric, BenchSuiteView.limit_line))]), || Engine.text("")),
															],
														),
														Html.div(
															"toolbar",
															[
																plot_controls,
																choice_group("Scale", [(NormalizedPerX, "Per unit"), (Log10, "Log–log"), (Linear, "Linear")].map(|(scale, label)| DrawFlame.toggle(label, "", own.map(|s| s.scale == scale), Engine.const(False), controls.update_by(own, |_, s| { ..s, scale })))),
															],
														),
													],
												),
												Html.p_s(d.map2(metric, BenchSuiteView.provenance), [Engine.class("check-note"), Engine.test_id("bench-provenance")]),
												Html.p_s(gaps.map(BenchPlots.guide), [Engine.class("check-note"), Engine.test_id("bench-guide")]),
												Engine.when(
													own.map(|s| !s.slice.0.is_empty()),
													|| Html.div(
														"toolbar",
														[
															Html.p_s(own.map(|s| "Sliced to ${s.slice.0} = ${s.slice.1}"), [Engine.class("muted")]),
															Html.button("Clear parameter slice", [], controls.update_by(own, |_, s| { ..s, slice: ("", "") })),
														],
													),
													|| Engine.text(""),
												),
												BenchSuiteView.scaling(d, metric, own.map(|s| s.scale), allowed, chosen, active),
												# What the scale left out, with the way to see it. An empty
												# chart says it itself.
												Engine.when(
													gaps.map(|g| g.drawn < g.total),
													|| Html.div(
														"toolbar",
														[
															Html.p_s(gaps.map(|g| if (g.drawn == 0) "" else BenchPlots.left_out(g)), [Engine.class("check-note"), Engine.test_id("bench-left-out")]),
															Engine.when(gaps.map(BenchPlots.linear_shows_more), || Html.button("Use Linear", [Engine.test_id("bench-use-linear")], controls.update_by(own, |_, s| { ..s, scale: Linear })), || Engine.text("")),
														],
													),
													|| Engine.text(""),
												),
											],
										),
										Html.div(
											"suite-panel",
											[
												Engine.element(
													"h3",
													[],
													[
														Engine.text_s(
															axes.map2(
																metric,
																|groups, name| if groups.len() == 2 {
																	"Each case, by ${groups.first() ?? ""} and ${groups.last() ?? ""}"
																} else {
																	"Median ${BenchSuiteView.in_sentence(name)} per case"
																},
															),
														),
													],
												),
												Engine.when(
													axes.map(|known| known.len() >= 2),
													|| CheckPage.fresh(d, || BenchSuiteView.parameters(d, axes, metric, chosen, active, controls, own)),
													|| BenchSuiteView.case_list(d, all_cases, chosen, metric, active),
												),
											],
										),
									],
								)
							},
						),
					],
				)
			},
		)
		CheckPage.body({
			data,
			token,
			kept,
			row: data.map(|d| Decode.first(d, "target")),
			evidence_title: is_scenario.map(
				|fixed| if fixed {
					"What the scenario cost"
				} else {
					"How the cost grows"
				},
			),
			has_figure: Engine.const(True),
			caption: data.map2(is_scenario, |d, fixed| if (fixed) "" else Fmt.plural(Decode.rows(d, "cases").keep_if(|c| Decode.uint(c, "probe_seq") == 0).len(), "case", "cases")),
			figure: [analysis],
			evidence: [],
			subjects: Engine.const([]),
			advice: data.map(BenchSuiteView.advice),
			next: [probe],
			details: [
				{ id: "case", label: "Every figure for the selected case", hidden: case_metrics.map(|rs| rs.is_empty()), body: || BenchSuiteView.measurements(case_metrics) },
				{ id: "growth", label: "How the growth was estimated", hidden: data.map(|d| Decode.rows(d, "growth").is_empty()), body: || BenchSuiteView.fits(data) },
			],
		})
	}

	## The narrowest function of the code under test that holds most of a CPU
	## cost at the largest size. What it calls in the standard library is
	## counted in it.
	Held : { name : Str, place : Str, share : F64 }

	holder : Decode.Slice, Str -> Try(BenchSuiteView.Held, [NoneStandsOut])
	holder = |data, metric| {
		share = |r| Decode.number(r, "share_largest") ?? 0
		own = if ["ns", "cpu_ns", "instructions", "cycles"].contains(metric) {
			Decode.rows(data, "functions").keep_if(|r| Decode.text(r, "series") == "cpu" and Decode.text(r, "kind") == "roc" and share(r) >= 0.5)
		} else {
			[]
		}
		narrow = own.fold(
			[],
			|best, r| if best.is_empty() or share(r) < share(best) {
				r
			} else {
				best
			},
		)
		if narrow.is_empty() {
			return Err(NoneStandsOut)
		}
		line = Decode.text(narrow, "line")
		Ok({
			name: Fmt.pretty_fn(Decode.text(narrow, "name")),
			place: if line.is_empty() {
				""
			} else {
				" (${Decode.text(narrow, "module")}, line ${line})"
			},
			share: share(narrow),
		})
	}

	## What to do about a cost over its limit, or what would settle one.
	advice : Decode.Slice -> Str
	advice = |data| {
		metric = BenchSuiteView.over_limit(data)
		if metric.is_empty() {
			GrowthLimit.advice(data)
		} else match BenchSuiteView.holder(data, metric) {
			Ok(f) => "Look for work in `${f.name}`${f.place} that is repeated as the size grows."
			Err(NoneStandsOut) => "Look for work that is repeated as the size grows."
		}
	}

	expect {
		fn_ = |name, kind, share| [("series", "cpu"), ("name", name), ("module", "Engine"), ("line", "44"), ("kind", kind), ("share_largest", share)]
		page = |rows| [("growth", [[("metric", "cpu_ns"), ("max_growth_declared", "Linear"), ("max_growth_judged", "1"), ("max_growth_over", "1")]]), ("functions", rows)]
		named = page([fn_("Engine.main", "roc", "1"), fn_("Engine.rescans", "roc", "0.9"), fn_("Builtin.List.fold", "builtin", "0.8"), fn_("Engine.rest", "roc", "0.1")])
		BenchSuiteView.advice(named) == "Look for work in `Engine.rescans` (Engine, line 44) that is repeated as the size grows."
			and BenchSuiteView.advice(page([fn_("Engine.main", "roc", "0.2")])) == "Look for work that is repeated as the size grows."
			and BenchSuiteView.holder(named, "allocs").is_err()
	}

	median_of : List(Decode.Row), Str -> Try(F64, [Missing])
	median_of = |rows, metric| Decode.number(rows.find_first(|r| Decode.text(r, "metric") == metric) ?? [], "median").map_err(|_| Missing)

	format_measure : Try(F64, [Missing]), Str -> Str
	format_measure = |value, metric| match value {
		Ok(n) => if metric == "ns" or metric.ends_with("bytes") {
			Fmt.unit(n, metric)
		} else if metric == "cpu_ns" {
			Fmt.unit(n, "ns")
		} else if metric == "instructions" {
			"${Fmt.compact(n)} insns"
		} else if metric == "cycles" {
			"${Fmt.compact(n)} cycles"
		} else if metric == "ipc" or metric == "effective_ghz" {
			Fmt.fixed(n, 2)
		} else {
			Fmt.compact(n)
		}
		Err(_) => "—"
	}

	case_list : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	case_list = |data, cases, selected_id, metric, active| {
		medians = data.map2(
			metric,
			|d, name| Dict.from_list(
				Decode.rows(d, "metrics").keep_if(|r| Decode.text(r, "metric") == name).map(|r| (Decode.text(r, "case_id"), BenchSuiteView.format_measure(Decode.number(r, "median").map_err(|_| Missing), name))),
			),
		)
		Html.div(
			"bench-case-list",
			[
				Engine.each(
					cases.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "case_id"))),
					|row| {
						id = row.field(|r| Decode.text(r, "case_id"))
						label = row.field(BenchPlots.case_label)
						median = medians.lift_row().map2(id, |values, key| values.get(key) ?? "—")
						pressed = selected_id.lift_row().map2(id, |now, key| now == key)
						Engine.element(
							"button",
							[
								Engine.attr("type", "button"),
								Engine.attr_s(
									"aria-pressed",
									pressed.map(
										|current| if current {
											"true"
										} else {
											"false"
										},
									),
								),
								Engine.on_click(Engine.handle_by(id, |key, _| [active.set(key)])),
							],
							[Engine.text_s(label), Html.span_s(median, [Engine.class("mono")])],
						)
					},
				),
			],
		)
	}

	measurements : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	measurements = |rows| {
		ready = rows.map(|rs| rs.map(BenchSuiteView.with_cells))
		Html.div(
			"",
			[
				Html.div("wide-only", [BenchSuiteView.measurement_table(ready)]),
				# On a phone the table is twice as wide as the screen.
				Html.div(
					"narrow-only bench-metrics",
					[
						Html.div("bench-metric-row bench-metric-head", ["Metric", "Median", "95% interval"].map(|head| Engine.element("span", [], [Engine.text(head)]))),
						Engine.each(
							ready.map(Engine.Rows.by_position),
							|entry| {
								row = entry.item()
								Engine.element(
									"details",
									[],
									[
										Engine.element(
											"summary",
											[],
											[
												Engine.element(
													"span",
													[Engine.class("bench-metric-row")],
													[
														Html.span_s(row.map(|r| Decode.text(r, "metric_label")), []),
														Html.span_s(row.map(|r| Decode.text(r, "median_fmt")), [Engine.class("mono")]),
														Html.span_s(row.map(BenchSuiteView.interval), []),
													],
												),
											],
										),
										CheckPage.facts(
											row.map(
												|r| [("Measurement", "accuracy"), ("25th percentile", "q1_fmt"), ("75th percentile", "q3_fmt"), ("Median absolute deviation", "mad_fmt")].map(|(label, key)| (label, Decode.text(r, key))),
											),
										),
									],
								)
							},
						),
					],
				),
			],
		)
	}

	interval : Decode.Row -> Str
	interval = |r| if BenchPlots.is_exact(Decode.text(r, "metric")) {
		"Exact"
	} else {
		"${Decode.text(r, "ci_low_fmt")} to ${Decode.text(r, "ci_high_fmt")}"
	}

	measurement_table : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	measurement_table = |rows| ReportTable.named(
		Called("Selected case measurements"),
		[
			BenchSuiteView.col("metric_label", "Metric"),
			BenchSuiteView.col("accuracy", "Measurement"),
			BenchSuiteView.col("median_fmt", "Median"),
			BenchSuiteView.col("q1_fmt", "25th percentile"),
			BenchSuiteView.col("q3_fmt", "75th percentile"),
			BenchSuiteView.col("mad_fmt", "Median absolute deviation"),
			BenchSuiteView.col("ci_low_fmt", "95% CI low"),
			BenchSuiteView.col("ci_high_fmt", "95% CI high"),
		],
		rows,
	)

	## The cells of one metric. A count is exact, so it has no interval.
	with_cells : Decode.Row -> Decode.Row
	with_cells = |r| {
		m = Decode.text(r, "metric")
		fmt = |k| BenchSuiteView.format_measure(Decode.number(r, k).map_err(|_| Missing), m)
		bound = |k| if (BenchPlots.is_exact(m)) "not applicable" else fmt(k)
		r.concat([
			("metric_label", friendly(m)),
			("accuracy", BenchSuiteView.accuracy(m)),
			("median_fmt", fmt("median")),
			("q1_fmt", fmt("q1")),
			("q3_fmt", fmt("q3")),
			("mad_fmt", fmt("mad")),
			("ci_low_fmt", bound("ci_low")),
			("ci_high_fmt", bound("ci_high")),
		])
	}

	expect {
		row = |metric| [("metric", metric), ("median", "4"), ("q1", "4"), ("q3", "4"), ("ci_low", "3"), ("ci_high", "5")]
		ends = |metric| ["ci_low_fmt", "ci_high_fmt"].map(|key| Decode.text(BenchSuiteView.with_cells(row(metric)), key))
		last = |metric| BenchSuiteView.scenario_cells(row(metric)).last()
		ends("allocs") == ["not applicable", "not applicable"] and ends("ns") == ["3 ns", "5 ns"]
			and last("allocs") == Ok("not applicable") and last("ns") == Ok("3 ns to 5 ns")
	}

	accuracy : Str -> Str
	accuracy = |metric| if metric == "instructions" or metric == "cycles" {
		"Hardware counter"
	} else if metric == "ipc" or metric == "effective_ghz" {
		"Hardware counter + wall clock"
	} else if metric == "cpu_ns" {
		"CPU time of the thread (sensitive to caches and clock speed)"
	} else if metric == "ns" {
		"Wall clock (load-sensitive)"
	} else {
		"Exact"
	}

	trust : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	trust = |data, case_, metrics| {
		flags = { data, case_, metrics }.Engine.Signal.map(
			|v| {
				run = Decode.first(v.data, "run_meta")
				target = Decode.first(v.data, "target")
				r = v.case_
				validity = Decode.slice("{\"validity\":[${Decode.text(target, "validity_json")}]}") ?? []
				machines = Decode.first(validity, "validity")
				busy = Decode.text(machines, "machine_busy")
				minor = Decode.uint(r, "minor_page_faults")
				major = Decode.uint(r, "major_page_faults")
				bimodals = v.metrics.fold(
					[],
					|acc, m| {
						if Decode.text(m, "bimodal") != "1" {
							acc
						} else {
							med = Decode.number(m, "median") ?? 0
							lo = Decode.number(m, "min_val") ?? (Decode.number(m, "q1") ?? med)
							hi = Decode.number(m, "max_val") ?? (Decode.number(m, "q3") ?? med)
							spread = if med.abs() > 0 {
								(hi - lo) / med.abs()
							} else {
								0
							}
							has_bounds = Decode.number(m, "min_val").is_ok() or Decode.number(m, "q1").is_ok()
							if has_bounds and spread < 0.01 {
								acc
							} else {
								name = friendly(Decode.text(m, "metric"))
								detail = if has_bounds and med.abs() > 0 {
									fmt = |x| BenchSuiteView.format_measure(Ok(x), Decode.text(m, "metric"))
									" (median ${fmt(med)}, range ${fmt(lo)}–${fmt(hi)}, ${Fmt.fixed(spread * 100, 1)}% spread)"
								} else {
									""
								}
								acc.append("Measured ${name} runs show two cost groups${detail}.")
							}
						}
					},
				)
				[
					(
						if Decode.text(run, "instrumented") == "1" {
							"Fuzz instrumentation changes instruction counts and times. Allocation counters still report directly observed events."
						} else {
							""
						}
					),
					(
						if Decode.text(run, "counter_backend") == "none" {
							"Hardware counters unavailable. Times and exact allocation metrics remain available."
						} else {
							""
						}
					),
					(
						# Before 0.12 a bench fitted the growth of time to the wall time.
						if !BenchPlots.growth_for(v.data, "ns").is_empty() {
							"CPU time was not recorded. The growth of time is that of the wall time, which other programs can lengthen."
						} else {
							""
						}
					),
					(
						if busy == "1" or busy == "true" {
							"The runner detected contention from other processes."
						} else {
							""
						}
					),
					(
						if Decode.text(r, "single_run") == "1" {
							"1 run — dispersion unknown."
						} else {
							""
						}
					),
					(
						if Decode.text(r, "at_floor") == "1" {
							"Below the measurement floor. Batch the work or choose a larger case."
						} else {
							""
						}
					),
					(
						if Decode.text(r, "wall_capped") == "1" {
							"The wall-time limit capped the planned runs."
						} else {
							""
						}
					),
				].concat(bimodals).concat([
					(
						if v.metrics.any(|m| (Decode.number(m, "drift_score") ?? 0).abs() > 0.05) {
							"Measured cost shifted by more than 5% between the first and second halves."
						} else {
							""
						}
					),
					(
						if minor > 0 and Decode.text(run, "counter_backend") == "proc_pid_rusage" {
							"Retired instructions include kernel work such as zero-filling faulted pages."
						} else {
							""
						}
					),
					(
						if major > 0 {
							"${Fmt.grouped(major)} major page faults occurred."
						} else {
							""
						}
					),
					Decode.text(r, "failed_reason"),
				]).drop_if(Str.is_empty).map_with_index(|text, n| { text, n })
			},
		)
		Html.div(
			"",
			[
				Engine.when(flags.map(|xs| xs.is_empty()), || Html.p("No measurement warnings or timing drift detected for this case.", "muted"), || Engine.text("")),
				Engine.each(flags.map(|xs| Engine.Rows.distinct(xs, |r| r.n.to_str())), |flag| Html.p_s(flag.field(|r| r.text), [Engine.class("banner warn")])),
				Html.p_s(
					data.map(
						|s| {
							r = Decode.first(s, "run_meta")
							scope = Decode.text(r, "counter_scope")
							if scope == "process_user_kernel" {
								"Instruction counter covers the process in user and kernel space."
							} else if scope == "thread_user_only" {
								"Instruction counter covers user space on the measuring thread."
							} else {
								""
							}
						},
					),
					[Engine.class("muted")],
				),
				Engine.when(
					case_.map(|r| Decode.uint(r, "unwind_samples") + Decode.uint(r, "unwind_dropped") > 0),
					|| {
						quality = case_.map(BenchSuiteView.unwind)
						Html.div(
							"",
							[
								Html.p_s(
									quality.map(|u| u.text),
									[
										Engine.class_s(
											quality.map(
												|u| if u.rate >= 0.98 {
													"muted"
												} else {
													"banner warn"
												},
											),
										),
									],
								),
								Engine.element(
									"meter",
									[
										Engine.attr("min", "0"),
										Engine.attr("max", "1"),
										Engine.attr("low", "0.8"),
										Engine.attr("high", "0.98"),
										Engine.attr("optimum", "1"),
										Engine.attr("aria-label", "Stack samples reaching the benchmark entry"),
										Engine.attr_s("value", quality.map(|u| Fmt.fixed(u.rate, 5))),
									],
									[],
								),
							],
						)
					},
					|| Engine.text(""),
				),
			],
		)
	}

	unwind : Decode.Row -> { rate : F64, text : Str }
	unwind = |r| {
		total = Decode.uint(r, "unwind_samples") + Decode.uint(r, "unwind_dropped")
		rate = if total == 0 {
			0
		} else {
			Decode.uint(r, "unwind_rooted").to_f64() / total.to_f64()
		}
		caveat = if rate < 0.8 {
			" · attribution withheld below 80%"
		} else if rate < 0.98 {
			" · attribution caveat below 98%"
		} else {
			""
		}
		{ rate, text: "${Fmt.share(rate)} of samples reached the benchmark entry${caveat} · ${Decode.uint(r, "unwind_dropped").to_str()} dropped · ${Decode.uint(r, "unwind_too_deep").to_str()} too deep · ${Decode.uint(r, "unwind_rule_misses").to_str()} unwind rule misses" }
	}

	scenario_cells : Decode.Row -> List(Str)
	scenario_cells = |r| {
		name = Decode.text(r, "metric")
		render = |key| BenchSuiteView.format_measure(Decode.number(r, key).map_err(|_| Missing), name)
		range = |lo, hi| if Decode.text(r, lo).is_empty() or Decode.text(r, hi).is_empty() {
			"—"
		} else {
			"${render(lo)} to ${render(hi)}"
		}
		[friendly(name), BenchSuiteView.accuracy(name), render("median"), range("q1", "q3"), if (BenchPlots.is_exact(name)) "not applicable" else range("ci_low", "ci_high")]
	}

	scenario_summary : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	scenario_summary = |metrics| Html.div(
		"bench-split-main",
		[
			Html.div(
				"suite-panel",
				[
					Html.h3("Recorded metrics", ""),
					ReportTable.view(
						["Metric", "Accuracy", "Median", "Middle 50%", "95% interval"],
						metrics.map(
							|rows| rows.map(BenchSuiteView.scenario_cells),
						),
					),
				],
			),
			Html.div(
				"suite-panel",
				[
					BenchSuiteView.allocation_bars("Memory traffic vs. peak live memory", metrics),
					Html.p_s(metrics.map(BenchSuiteView.churn), [Engine.class("check-note")]),
				],
			),
		],
	)

	scaling : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Chart.Scale), Signal(ctx, List(Str)), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	scaling = |data, metric, scale, allowed, selected, active| {
		plot = { data, metric, scale, allowed, selected }.Engine.Signal.map(|v| BenchPlots.scaling(v.data, v.metric, v.scale, v.allowed, v.selected))
		Html.div(
			"suite-lenses",
			[
				Chart.view("bench-scaling", "Cost by size", plot, |id| [active.set(id)]),
			],
		)
	}

	## What the metric's own growth says, and any other cost that grows more.
	## The top of the page says it for the cost that broke its limit, so it is
	## not said again.
	growth_line : Decode.Slice, Str -> Str
	growth_line = |data, metric| {
		fit = BenchPlots.growth_for(data, metric)
		class = Decode.text(fit, "class")
		why = Decode.text(fit, "unsettled_reason")
		instrumented = Decode.text(Decode.first(data, "run_meta"), "instrumented") == "1" and metric.ends_with("ns")
		growth = if instrumented and class != "unsettled" {
			"In this instrumented run, ${BenchSuiteView.in_sentence(metric)} looks ${class}"
		} else {
			"${friendly(metric)} growth: ${class}"
		}
		because = if why.is_empty() {
			"."
		} else {
			": ${why}."
		}
		own = match BenchPlots.verdict(data, fit) {
			_ if class.is_empty() => ""
			Exceeds(name) if BenchSuiteView.top_names(data, name) => ""
			# The top of the page says the growth itself.
			_ if Outcome.target(data, Decode.first(data, "target")).sentence.contains("Measured growth: ${class}.") and metric == Decode.text(Decode.first(data, "run_meta"), "headline_metric") => ""
			# The next line says what this leaves open, and the details say why.
			NotJudged(_) => if class == "unsettled" {
				""
			} else {
				"${growth}."
			}
			NoLimit => "${growth}${because}"
			_ => "${growth}."
		}
		Str.join_with([own, BenchSuiteView.steeper(data, metric)].drop_if(Str.is_empty), " ")
	}

	top_names : Decode.Slice, Str -> Bool
	top_names = |data, limit| {
		top = Outcome.target(data, Decode.first(data, "target")).sentence
		top.contains("declared ${limit} limit") or top.contains("declared limit of ${limit}")
	}

	in_sentence : Str -> Str
	in_sentence = BenchPlots.in_sentence

	expect BenchSuiteView.in_sentence("cpu_ns") == "CPU time" and BenchSuiteView.in_sentence("alloc_bytes") == "requested bytes"

	## What the plotted cost says about the declared limit, apart from the
	## shape of its growth: a shape that was measured is not a verdict.
	limit_line : Decode.Slice, Str -> Str
	limit_line = |data, metric| {
		fit = BenchPlots.growth_for(data, metric)
		name = friendly(metric)
		match BenchPlots.verdict(data, fit) {
			NoLimit => match Decode.rows(data, "growth").find_first(|r| BenchPlots.verdict(data, r) != NoLimit) {
				Ok(held) => "The declared ${Decode.text(held, "max_growth_declared")} limit is on ${BenchPlots.in_sentence(Decode.text(held, "metric"))}, not on this cost."
				Err(_) => ""
			}
			Within(limit) => "${name} is within the declared ${limit} limit."
			# Where the top of the page says it, say what holds the cost.
			Exceeds(limit) => if BenchSuiteView.top_names(data, limit) {
				match BenchSuiteView.holder(data, metric) {
					Ok(f) => "At the largest size, ${if (f.share >= 1) "all" else Fmt.share(f.share)} of the CPU samples are in `${f.name}` or in what it calls."
					Err(NoneStandsOut) => ""
				}
			} else {
				"${name} is over the declared ${limit} limit."
			}
			NotJudged(_) => GrowthLimit.beside_plot(data, fit)
		}
	}

	expect {
		page = |over| [("run_meta", [[("headline_metric", "cpu_ns")]]), ("growth", [[("metric", "cpu_ns"), ("class", "quadratic"), ("max_growth_declared", "Linear"), ("max_growth_judged", "1"), ("max_growth_over", over)], [("metric", "allocs"), ("class", "constant")]])]
		BenchSuiteView.limit_line(page("1"), "cpu_ns") == "CPU time is over the declared Linear limit."
			and BenchSuiteView.limit_line(page("0"), "cpu_ns") == "CPU time is within the declared Linear limit."
			and BenchSuiteView.limit_line(page("1"), "allocs") == "The declared Linear limit is on CPU time, not on this cost."
			and BenchSuiteView.limit_line([], "allocs").is_empty()
	}

	## Where the figures of the selected cost come from, and what can change
	## them. A limit of one source is not said about another.
	provenance : Decode.Slice, Str -> Str
	provenance = |data, metric| {
		inflated = if Decode.text(Decode.first(data, "run_meta"), "instrumented") == "1" {
			" Fuzzing instrumentation makes it higher than normal."
		} else {
			""
		}
		match metric {
			"cpu_ns" => "Processor time of the measured thread, without waits. Caches and the clock speed can change it.${inflated}"
			"ns" => "Elapsed time by the monotonic clock, waits included. Other programs can make it longer.${inflated}"
			"instructions" | "cycles" | "ipc" | "effective_ghz" => "Read from the hardware counters.${inflated}"
			"allocs" | "alloc_bytes" | "requested_bytes" | "realloc_moved_bytes" | "moved_bytes" | "peak_live_bytes" | "short_lived_allocs" => "Counted by the allocator, not timed."
			_ => ""
		}
	}

	expect {
		data = [("run_meta", [[("instrumented", "1")]])]
		BenchSuiteView.provenance(data, "cpu_ns").contains("instrumentation") and !BenchSuiteView.provenance(data, "alloc_bytes").contains("instrumentation") and !BenchSuiteView.provenance([], "ns").contains("instrumentation")
			# Two clocks, and the reader sees which of them counts the waits.
			and BenchSuiteView.provenance([], "cpu_ns").contains("without waits") and BenchSuiteView.provenance([], "ns").contains("waits included")
	}

	## Another cost that grows faster than the plotted one and than linearly. Only
	## two fits can be compared. A plotted cost without a fit has an unknown
	## growth, not none, unless every size cost nothing.
	steeper : Decode.Slice, Str -> Str
	steeper = |data, metric| {
		exponent = |r| Decode.number(r, "exponent")
		steep = Decode.rows(data, "growth").keep_if(|r| Decode.uint(r, "points") >= 2 and Decode.text(r, "metric") != metric and (exponent(r).map_ok(|n| n >= 1.35) ?? False))
		over = match exponent(BenchPlots.growth_for(data, metric)) {
			Ok(plotted) => steep.keep_if(|r| exponent(r).map_ok(|n| n > plotted + 0.05) ?? False)
			Err(_) => if (BenchPlots.gaps(data, metric, Linear, []).all_zero) steep else []
		}
		worst = over.fold(
			[],
			|best, r| match (exponent(r), exponent(best)) {
				(Ok(n), Ok(most)) if n <= most => best
				_ => r
			},
		)
		if worst.is_empty() {
			""
		} else {
			"${friendly(Decode.text(worst, "metric"))} growth is steeper than that of ${BenchPlots.in_sentence(metric)}: ${Decode.text(worst, "class")}."
		}
	}

	over_limit : Decode.Slice -> Str
	over_limit = |data| Decode.text(
		Decode.rows(data, "growth").find_first(
			|r| match BenchPlots.verdict(data, r) {
				Exceeds(_) => True
				_ => False
			},
		) ?? [],
		"metric",
	)

	## How far to trust the shares of functions for one case.
	stack_note : Decode.Row -> Str
	stack_note = |r| {
		quality = BenchSuiteView.unwind(r)
		if Decode.uint(r, "unwind_samples") + Decode.uint(r, "unwind_dropped") == 0 {
			""
		} else if quality.rate >= 0.98 {
			"${Fmt.share(quality.rate)} of the samples have a whole stack."
		} else {
			"Only ${Fmt.share(quality.rate)} of the samples have a whole stack, so the shares of functions are lower bounds."
		}
	}

	fits : Signal(ctx, Decode.Slice) -> Elem(ctx)
	fits = |data| ReportTable.named(
		Called("Fit details"),
		[
			BenchSuiteView.col("metric_label", "Metric"),
			BenchSuiteView.col("axis_name", "Axis"),
			BenchSuiteView.col("class", "Growth"),
			ReportTable.quiet("limit", "Declared limit"),
			BenchSuiteView.col("points", "Cases"),
			BenchSuiteView.col("r2", "R²"),
			BenchSuiteView.col("misfit", "Misfit"),
			ReportTable.quiet("unsettled_reason", "Why it is unsettled"),
		],
		data.map(
			|d| Decode.rows(d, "growth").map(
				|r| [
					("metric_label", friendly(Decode.text(r, "metric"))),
					(
						"limit",
						match BenchPlots.verdict(d, r) {
							NoLimit => ""
							Within(name) => "${name}: within"
							Exceeds(name) => "${name}: exceeds"
							NotJudged(name) => "${name}: not judged"
						},
					),
				].concat(
					r.map(
						|(key, value)| (
							key,
							if ["r2", "misfit"].contains(key) {
								F64.from_str(value).map_ok(|n| Fmt.fixed(n, 3)) ?? value
							} else {
								value
							},
						),
					),
				),
			),
		),
	)

	parameters : Signal(ctx, Decode.Slice), Signal(ctx, List(Str)), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str), Engine.State(ctx, BenchSuiteView.Settings), Signal(ctx, BenchSuiteView.Settings) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	parameters = |data, axes, metric, selected, active, settings, own| Engine.state(
		{ x: "", y: "" },
		|axes_chosen| {
			options = axes.lift()
			x = options.map2(
				axes_chosen.signal(),
				|known, opts| if known.contains(opts.x) {
					opts.x
				} else {
					known.first() ?? ""
				},
			)
			y_options = options.map2(x, |known, axis| known.drop_if(|name| name == axis))
			y = y_options.map2(
				axes_chosen.signal(),
				|known, opts| if known.contains(opts.y) {
					opts.y
				} else {
					known.first() ?? ""
				},
			)
			geometry = { data: data.lift(), x, y, metric: metric.lift(), selected: selected.lift() }.Engine.Signal.map(|r| BenchPlots.grid(r.data, r.x, r.y, r.metric, r.selected))
			Html.div(
				"",
				[
					Html.div(
						"toolbar",
						[
							Html.select(
								Engine.const("Column parameter"),
								x,
								options.map(|xs| Engine.Rows.distinct(xs, |v| v)),
								{ key: |v| v, label: |v| v },
								[],
								axes_chosen.set_value(
									|s, event| match event {
										Chose(key) => { ..s, x: key }
										NotOffered => s
									},
								),
							),
							Html.select(
								Engine.const("Row parameter"),
								y,
								y_options.map(|xs| Engine.Rows.distinct(xs, |v| v)),
								{ key: |v| v, label: |v| v },
								[],
								axes_chosen.set_value(
									|s, event| match event {
										Chose(key) => { ..s, y: key }
										NotOffered => s
									},
								),
							),
						],
					),
					Chart.view(
						"",
						"Cost per unit by parameter",
						geometry,
						|id| if id.starts_with("@") {
							[]
						} else {
							[active.set(id)]
						},
					),
					Html.select(
						Engine.const("Show row in Scaling"),
						own.lift().map2(
							y,
							|s, axis| if s.slice.0 == axis {
								s.slice.1
							} else {
								""
							},
						),
						data.lift().map2(y, |d, axis| Engine.Rows.distinct([""].concat(unique(Decode.rows(d, "params").keep_if(|r| Decode.text(r, "param_name") == axis).map(|r| Decode.text(r, "param_value")))), |v| v)),
						{
							key: |v| v,
							label: |v| if v.is_empty() {
								"Slice scaling by row…"
							} else {
								v
							},
						},
						[],
						settings.lift().set_value_by(
							{ y, now: own.lift() }.Engine.Signal.map(|v| v),
							|_, held, event| match event {
								Chose(value) => if value.is_empty() {
									{ ..held.now, slice: ("", "") }
								} else {
									{ ..held.now, lens: "Scaling", slice: (held.y, value) }
								}
								NotOffered => held.now
							},
						),
					),
					Html.p("Darker cells have greater cost per unit. Click a cell to inspect its case, or slice the scaling chart by a parameter row above.", "muted"),
				],
			)
		},
	)

	functions : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), Signal(ctx, Decode.Row), Signal(ctx, List(Str)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	functions = |data, series_key, chosen, case_cell, focus, case_, allowed| {
		rows = data.map2(series_key, |d, s| BenchPlots.function_rows(d, s).map(|r| r.append(("pretty_name", Fmt.pretty_fn(Decode.text(r, "name"))))))
		frames = data.map2(rows, |d, rs| rs.concat(Decode.rows(d, "frames")))
		choices = rows.map(DrawFlame.choices)
		current = { frames, choices, focus: focus.signal() }.Engine.Signal.map(|v| DrawFlame.choice_id(v.frames, v.choices, v.focus))
		geometry = { data, series_key, chosen, focus: focus.signal().map(DrawFlame.focus_key), allowed }.Engine.Signal.map(|v| BenchPlots.contribution(v.data, v.series_key, v.chosen, v.focus, v.allowed))
		table_rows = rows.map(
			|rs| rs.map(
				|r| {
					share_fmt = match Decode.number(r, "share_largest") {
						Ok(n) => Fmt.share(n)
						Err(_) => "—"
					}
					r.append(("share_fmt", share_fmt))
				},
			),
		)
		Engine.when(
			case_.map2(series_key, |row, series| series == "cpu" and Decode.uint(row, "unwind_samples") + Decode.uint(row, "unwind_dropped") > 0 and BenchSuiteView.unwind(row).rate < 0.8),
			||
				Html.p("Too few CPU samples reached the benchmark entry for function growth attribution. The call-stack graph still shows the recorded samples.", "banner warn"),
			|| Html.div(
				"suite-lenses",
				[
					Chart.view(
						"bench-function-areas",
						"Share of work by function across sizes",
						geometry,
						|key| match key.split_on("|") {
							[id, case_id] => [focus.set(id), case_cell.set(case_id)]
							_ => []
						},
					),
					BenchSuiteView.missing_profile(data, series_key),
					Html.p("A function's share includes everything it called, so the lines add up to more than 100%. The table says how each function's own share of the cost grows with the size.", "muted"),
					SliceUi.pick_with(choices, "frame_id", "choice", "Function", current, focus),
					ReportTable.named(
						Titled("Function attribution"),
						[
							BenchSuiteView.col("pretty_name", "Function"),
							BenchSuiteView.col("module", "Module"),
							BenchSuiteView.col("share_fmt", "Largest-case share"),
							BenchSuiteView.col("class", "Growth"),
							ReportTable.quiet("via_callee", "Via callee"),
						],
						table_rows,
					),
				],
			),
		)
	}

	## Names the cases without a profile. The limits say why.
	missing_profile : Signal(ctx, Decode.Slice), Signal(ctx, Str) -> Elem(ctx)
	missing_profile = |data, series_key| {
		names = data.map2(series_key, BenchPlots.unprofiled)
		Engine.when(
			names.map(|ns| !ns.is_empty()),
			|| Html.p_s(names.map(|ns| "There is no profile at ${Str.join_with(ns, ", ")}, so no share is known there."), [Engine.test_id("missing-profile")]),
			|| Engine.text(""),
		)
	}

	allocations : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	allocations = |data, case_, metrics, focus| {
		sites = SliceUi.selected_rows(data, case_, "alloc_sites", "case_id").map(
			|rs| rs.map(
				|r| {
					line = Decode.uint(r, "line")
					mod_ = Decode.text(r, "module")
					loc = if line > 0 {
						"${mod_}:${line.to_str()}"
					} else {
						mod_
					}
					caller_raw = Decode.text(r, "caller_name")
					caller = if caller_raw.is_empty() {
						"—"
					} else {
						Fmt.pretty_fn(caller_raw)
					}
					pretty = Fmt.pretty_fn(Decode.text(r, "name"))
					r.concat([("pretty_name", pretty), ("location_fmt", loc), ("caller_fmt", caller)])
				},
			),
		)
		choices = sites.map(DrawFlame.choices)
		current = { sites, choices, focus: focus.signal() }.Engine.Signal.map(|v| DrawFlame.choice_id(v.sites, v.choices, v.focus))
		Html.div(
			"suite-lenses",
			[
				BenchSuiteView.allocation_bars("Allocation traffic and working set", metrics),
				Html.p_s(metrics.map(BenchSuiteView.churn), [Engine.class("muted")]),
				Engine.when(
					sites.map2(metrics, |found, costs| found.is_empty() and (BenchSuiteView.median_of(costs, "allocs") ?? 0) > 0),
					|| Html.p("This case allocated, but no allocation profile of it was recorded. Where it allocated is not known.", ""),
					|| Engine.text(""),
				),
				SliceUi.pick_with(choices, "frame_id", "choice", "Allocation site", current, focus),
				ReportTable.named(
					Titled("Allocation sites for selected case"),
					[
						BenchSuiteView.col("pretty_name", "Function"),
						BenchSuiteView.col("location_fmt", "Location"),
						BenchSuiteView.col("caller_fmt", "Caller"),
						BenchSuiteView.col("allocs_fmt", "Allocations"),
						BenchSuiteView.col("requested_fmt", "Requested"),
						BenchSuiteView.col("moved_fmt", "Copied on grow"),
						BenchSuiteView.col("peak_fmt", "Peak live"),
						BenchSuiteView.col("short_fmt", "Short-lived"),
						BenchSuiteView.col("cow_fmt", "Copy-on-write"),
					],
					sites.map(
						|rs| rs.map(
							|r| {
								fmt_b = |k| match Decode.number(r, k) {
									Ok(n) => Fmt.unit(n, "bytes")
									Err(_) => "—"
								}
								fmt_u = |k| Fmt.grouped(Decode.uint(r, k))
								cow = if Decode.text(r, "is_cow_copy") == "1" {
									"Yes"
								} else {
									"No"
								}
								r.concat([
									("allocs_fmt", fmt_u("allocs")),
									("requested_fmt", fmt_b("requested_bytes")),
									("moved_fmt", fmt_b("moved_bytes")),
									("peak_fmt", fmt_b("peak_live_bytes")),
									("short_fmt", fmt_u("short_lived_allocs")),
									("cow_fmt", cow),
								])
							},
						),
					),
				),
			],
		)
	}

	allocation_bars : Str, Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	allocation_bars = |label, metrics| {
		bars = metrics.map(BenchSuiteView.memory_bars)
		Html.div(
			"",
			[
				Html.h3(label, ""),
				Html.p_s(bars.map(BenchSuiteView.memory_note), [Engine.class("muted"), Engine.test_id("bench-memory-note")]),
				Engine.each(
					bars.map(|xs| Engine.Rows.distinct(xs, |r| r.key)),
					|bar| Html.div(
						"suite-memory-bar",
						[
							Html.div(
								"suite-memory-label",
								[
									Engine.text_s(bar.field(|r| r.title)),
									Html.span_s(bar.field(|r| Fmt.unit(r.value, "bytes")), [Engine.class("mono")]),
								],
							),
							Html.div(
								"suite-memory-track",
								[
									Html.div_attrs(
										[
											Engine.class_s(bar.field(|r| "suite-memory-fill ${r.color}")),
											Engine.attr_s("style", bar.field(|r| "width:${r.fraction}")),
										],
										[],
									),
								],
							),
						],
					),
				),
			],
		)
	}

	MemoryBar : { title : Str, key : Str, color : Str, value : F64, fraction : Str }

	## A counter that was not recorded has no bar. One that counted zero has.
	memory_bars : List(Decode.Row) -> List(BenchSuiteView.MemoryBar)
	memory_bars = |rows| {
		of = |title, key, color, names| match names.keep_oks(|name| BenchSuiteView.median_of(rows, name)) {
			[] => []
			found => [{ title, key, color, value: Stats.max(found) }]
		}
		values = of("Total bytes requested", "requested", "requested", ["requested_bytes", "alloc_bytes"])
			.concat(of("Bytes copied while growing buffers", "copied", "copied", ["realloc_moved_bytes"]))
			.concat(of("Peak live memory", "live", "live", ["peak_live_bytes"]))
		high = values.fold(0.F64, |largest, row| largest.max(row.value))
		values.map(|r| { title: r.title, key: r.key, color: r.color, value: r.value, fraction: Fmt.share(if (high > 0) r.value / high else 0) })
	}

	memory_note : List(BenchSuiteView.MemoryBar) -> Str
	memory_note = |bars| if bars.is_empty() {
		"The allocation counters were not recorded for this case."
	} else if bars.all(|b| b.value == 0) {
		"This case allocated no memory."
	} else {
		""
	}

	expect {
		row = |name, n| [("metric", name), ("median", n)]
		none = BenchSuiteView.memory_bars([row("ns", "5")])
		zero = BenchSuiteView.memory_bars([row("alloc_bytes", "0"), row("peak_live_bytes", "0")])
		some = BenchSuiteView.memory_bars([row("alloc_bytes", "8"), row("realloc_moved_bytes", "0")])
		none.is_empty() and BenchSuiteView.memory_note(none) == "The allocation counters were not recorded for this case."
			and zero.map(|b| (b.key, b.fraction)) == [("requested", "0.0%"), ("live", "0.0%")] and BenchSuiteView.memory_note(zero) == "This case allocated no memory."
			and some.map(|b| b.value) == [8, 0] and BenchSuiteView.memory_note(some).is_empty()
	}

	churn : List(Decode.Row) -> Str
	churn = |rows| {
		measure = |metric| Decode.number(rows.find_first(|r| Decode.text(r, "metric") == metric) ?? [], "median")
		traffic = match measure("requested_bytes") {
			Ok(n) => Ok(n)
			Err(_) => measure("alloc_bytes")
		}
		ratio = match (traffic, measure("peak_live_bytes")) {
			(Ok(requested), Ok(peak)) => if peak > 0 {
				"Churn ${Fmt.fixed(requested / peak, 2)}× peak live bytes"
			} else {
				""
			}
			_ => ""
		}
		life = match (measure("short_lived_allocs"), measure("allocs")) {
			(Ok(short), Ok(total)) => if total > 0 {
				"${Fmt.share(short / total)} of allocations were short-lived"
			} else {
				""
			}
			_ => ""
		}
		Str.join_with([ratio, life].drop_if(Str.is_empty), " · ")
	}

	case_url : Str, Decode.Row, Str -> Str
	case_url = |base, case_, suffix| {
		id = Decode.text(case_, "case_id")
		if id.is_empty() {
			""
		} else {
			"${base}/${suffix}?case=${id}"
		}
	}

	runs : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Engine.Cell(st, SqlView.State) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	runs = |base, token, case_, metrics, sql| {
		request = base.map2(case_, |url, row| BenchSuiteView.case_url(url, row, "runs"))
		Engine.when(
			request.map(|u| !u.is_empty()),
			|| Engine.remount_on(request, || Api.slice(token, request, |data| BenchRuns.view(data, metrics.lift(), BenchSuiteView.all_runs(token.lift(), case_.lift(), metrics.lift(), sql)))),
			|| Html.p("No case selected.", "muted"),
		)
	}

	## The way to every run of the case. The query is put in the editor as the
	## SQL view's own queries are, so the reader's draft waits there.
	all_runs : Signal(ctx, Str), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Engine.Cell(st, SqlView.State) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	all_runs = |token, case_, metrics, sql| Html.div(
		"toolbar",
		[
			Engine.element(
				"a",
				[
					Engine.attr_s("href", token.map(|key| Route.link(Sql, key))),
					Engine.test_id("bench-runs-sql"),
					Engine.on_click(
						Engine.handle_by(
							case_.map(|r| SqlView.runs_of(Decode.text(r, "case_id"))),
							|preset, _| [sql.update(|s| SqlView.run(SqlView.load(s, preset), preset.label))],
						),
					),
				],
				[Engine.text("See all runs in SQL")],
			),
			Html.p_s(
				metrics.map(
					|rs| {
						total = Decode.uint(rs.find_first(|r| Decode.text(r, "metric") == "ns") ?? [], "n")
						if total > SqlView.row_limit {
							"SQL shows the slowest ${Fmt.grouped(SqlView.row_limit)} of ${Fmt.grouped(total)} runs."
						} else {
							""
						}
					},
				),
				[Engine.class("muted"), Engine.test_id("bench-runs-cap")],
			),
		],
	)

	Fetched : { cpu : Api.Load, bytes : Api.Load }

	## The recorded source, with the selected case's own stacks beside it.
	source : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Decode.Row), Engine.Cell(st, Str), [Cpu, Memory] -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	source = |data, base, token, case_, focus, lead| {
		request = base.map2(case_, |url, row| BenchSuiteView.case_url(url, row, "flame"))
		blank : BenchSuiteView.Fetched
		blank = { cpu: Waiting, bytes: Waiting }
		Html.div(
			"suite-panel",
			[
				Html.h3("What each line cost", ""),
				Engine.when(
					data.map(|d| Decode.rows(d, "sources").is_empty()),
					|| Html.p_s(data.map(SourcePane.no_source), [Engine.class("muted"), Engine.test_id("no-source")]),
					|| Engine.remount_on(
						request,
						|| Engine.state(
							blank,
							|held| {
								ask = |series| request.lift().map2(
									token.lift(),
									|url, key| if url.is_empty() {
										("", "")
									} else {
										("${url}&series=${series}", key)
									},
								)
								get = |(url, key)| if url.is_empty() {
									[]
								} else {
									[Api.get(key, url)]
								}
								failed = held.signal().map(
									|h| [h.cpu, h.bytes].fold(
										"",
										|out, load| match load {
											Failed(why) => why
											_ => out
										},
									),
								)
								Html.div(
									"suite-lenses",
									[
										Engine.keep_current(ask("cpu"), get, held.on_result(|h, _, result| { ..h, cpu: Api.loaded(result) })),
										Engine.keep_current(ask("alloc_bytes"), get, held.on_result(|h, _, result| { ..h, bytes: Api.loaded(result) })),
										Engine.when(failed.map(|why| !why.is_empty()), || Html.p_s(failed.map(|why| "Some line costs could not be loaded. ${why}"), [Engine.class("banner warn")]), || Engine.text("")),
										Engine.state(
											"",
											|picked| SourcePane.browse({
												uid: "bench-source",
												token: token.lift().lift(),
												data: data.lift().lift(),
												stacks: held.signal().lift().map(|h| { cpu: { doc: Api.contents(h.cpu), name: "cpu" }, bytes: { doc: Api.contents(h.bytes), name: "alloc_bytes" }, lead }),
												focus: focus.signal(),
												picked,
											}),
										),
									],
								)
							},
						),
					),
				),
			],
		)
	}

	flame_graph : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, Bool), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	flame_graph = |base, token, cases, case_, scenario, series_key, compare, focus| {
		options = { cases, case_, scenario }.Engine.Signal.map(
			|r| {
				selected = Decode.text(r.case_, "case_id")
				sel_x = BenchSuiteView.case_x(r.case_)
				sel_lbl = Decode.text(r.case_, "label")
				kept = r.cases.keep_if(|row| Decode.text(row, "case_id") != selected and Decode.uint(row, "probe_seq") == 0 and Decode.text(row, "failed_reason").is_empty())
				smaller = kept.keep_if(|row| Decode.text(row, "in_fit") == "1" and BenchSuiteView.case_x(row) < sel_x).sort_with(
					|a, b| if BenchSuiteView.case_x(a) < BenchSuiteView.case_x(b) {
						Before
					} else if BenchSuiteView.case_x(a) > BenchSuiteView.case_x(b) {
						After
					} else {
						Same
					},
				)
				base_row = smaller.first() ?? []
				default = if r.scenario {
					""
				} else {
					Decode.text(base_row, "case_id")
				}
				base_lbl = Decode.text(base_row, "label")
				{
					default,
					default_label: if default.is_empty() {
						"Single case (default)"
					} else {
						"Compare ${base_lbl} → ${sel_lbl} (default)"
					},
					rows: if r.scenario {
						[]
					} else {
						kept
					},
				}
			},
		)
		other = options.map2(
			compare.signal(),
			|v, id| if id == "single" {
				""
			} else if v.rows.any(|r| Decode.text(r, "case_id") == id) {
				id
			} else {
				v.default
			},
		)
		choices = options.map(|v| [[("case_id", ""), ("label", v.default_label)], [("case_id", "single"), ("label", "Single case")]].concat(v.rows))
		request = { base, selected: case_, other, series_key }.Engine.Signal.map(
			|r| {
				url = BenchSuiteView.case_url(r.base, r.selected, "flame")
				to = Decode.text(r.selected, "case_id")
				if url.is_empty() {
					""
				} else if r.other.is_empty() {
					"${url}&series=${r.series_key}"
				} else {
					"${r.base}/flame?case=${r.other}&diff_case=${to}&series=${r.series_key}"
				}
			},
		)
		Html.section(
			"Call-stack comparison",
			"",
			[
				Engine.when(scenario.map(|fixed| !fixed), || SliceUi.pick(choices.map(|rs| rs.map(|r| r.append(("choice", BenchPlots.case_label(r))))), "case_id", "choice", "Compare with", compare), || Engine.text("")),
				Engine.when(
					request.map(|u| !u.is_empty()),
					|| Engine.remount_on(
						request,
						|| Api.slice(
							token,
							request,
							|data|
								Engine.when(other.lift().map(|id| !id.is_empty()), || DrawFlame.diff_view(data, focus), || DrawFlame.bench_graph(data, series_key.lift(), focus)),
						),
					),
					|| Html.p("No case selected.", "muted"),
				),
			],
		)
	}

}

## Buttons of which one is chosen. Each tells its own state.
choice_group : Str, List(Elem(ctx)) -> Elem(ctx)
choice_group = |label, buttons| Html.div_attrs([Engine.class("bench-segment"), Engine.attr("role", "group"), Engine.attr("aria-label", label)], buttons)

friendly : Str -> Str
friendly = Fmt.metric_label

unique : List(Str) -> List(Str)
unique = |keys| keys.fold(
	[],
	|seen, key| if seen.contains(key) {
		seen
	} else {
		seen.append(key)
	},
)

## The page once said "exceeds declared limit" about every metric, and
## repeated the exponent that the class already gives.
growth_page : Str, List((Str, Str)) -> Decode.Slice
growth_page = |trust_, extra| {
	fit = |metric, exponent| [("metric", metric), ("points", "6"), ("exponent", exponent), ("class", "n^${exponent} (quadratic)")].concat(extra)
	[
		("target", [[("trust_level", trust_)]]),
		("run_meta", [[("headline_metric", "ns")]]),
		("metrics", [[("case_id", "1"), ("metric", "ns"), ("median", "2000")]]),
		("growth", [fit("ns", "1.91"), fit("alloc_bytes", "2.05")]),
	]
}

## The top of the page says what broke the limit. The chart says it only when
## another cost is plotted.
expect {
	limit = [("max_growth_declared", "Linear"), ("max_growth_over", "1"), ("max_growth_judged", "1")]
	page = growth_page("full", limit)
	failed = page.drop_if(|(key, _)| key == "target").append(("target", [[("target_id", "1"), ("kind", "bench_workload"), ("status", "finding"), ("failure_reason", "Wall time grows quadratically with size (n^1.91), over the declared Linear limit")]]))
	line = BenchSuiteView.growth_line(failed, "ns")
	line == "Requested bytes growth is steeper than that of wall time: n^2.05 (quadratic)."
		and BenchSuiteView.growth_line(page, "ns").starts_with("Wall time growth: n^1.91 (quadratic).")
		and BenchSuiteView.limit_line(page, "ns") == "Wall time is over the declared Linear limit."
		and BenchSuiteView.growth_line(failed, "alloc_bytes") == "Requested bytes growth: n^2.05 (quadratic)."
		and BenchSuiteView.over_limit(page) == "ns"
}

expect {
	page = growth_page("full", [("max_growth_declared", "Linear"), ("max_growth_over", "0"), ("max_growth_judged", "0")])
	fuzzed = page.map(
		|(key, rows)| if key == "run_meta" {
			(key, rows.map(|r| r.append(("instrumented", "1"))))
		} else {
			(key, rows)
		},
	)
	BenchSuiteView.limit_line(page, "ns") == "The measurements do not settle the Linear limit." and BenchSuiteView.limit_line(page, "alloc_bytes").starts_with("The declared Linear limit is on wall time")
		and BenchSuiteView.limit_line(fuzzed, "ns") == "The Linear limit was not evaluated."
		and BenchSuiteView.growth_line(fuzzed, "ns").starts_with("In this instrumented run, wall time looks n^1.91 (quadratic).")
		and BenchSuiteView.growth_line(fuzzed, "alloc_bytes").starts_with("Requested bytes growth: ")
}

## The top of the page has said the growth of the cost with the open limit.
expect {
	page = growth_page("full", [("max_growth_declared", "Linear"), ("max_growth_over", "0"), ("max_growth_judged", "0")])
	told = page.drop_if(|(key, _)| key == "target").append(("target", [[("target_id", "1"), ("kind", "bench_workload"), ("status", "verified"), ("trust_level", "caveat")]])).append(("notes", [[("note_id", "1"), ("target_id", "1"), ("severity", "caveat"), ("code", "max_growth_not_judged"), ("message", "The declared Linear limit was not judged against size: a --fuzz build distorts time.")]]))
	BenchSuiteView.growth_line(told, "ns") == "Requested bytes growth is steeper than that of wall time: n^2.05 (quadratic)."
}

## A cost without a fit has no growth to compare with. One that is zero at every
## size has none.
expect {
	page = growth_page("full", [])
	without = |medians| page.map(
		|(key, rows)| match key {
			"growth" => (key, rows.keep_if(|r| Decode.text(r, "metric") != "ns"))
			"metrics" => (key, medians.map_with_index(|m, i| [("case_id", i.to_str()), ("metric", "ns"), ("median", m)]))
			_ => (key, rows)
		},
	).append(("cases", medians.map_with_index(|_, n| [("case_id", n.to_str()), ("x_value", (n + 1).to_str())])))
	unfitted = page.map(|(key, rows)| if (key == "growth") (key, rows.map(|r| if (Decode.text(r, "metric") == "ns") r.drop_if(|(k, _)| k == "exponent") else r)) else (key, rows))
	said = "Requested bytes growth is steeper than that of wall time: n^2.05 (quadratic)."
	BenchSuiteView.steeper(page, "ns") == said
		and BenchSuiteView.steeper(unfitted, "ns").is_empty()
		and BenchSuiteView.steeper(without(["2", "9"]), "ns").is_empty()
		and BenchSuiteView.steeper(without(["0", ""]), "ns").is_empty()
		and BenchSuiteView.steeper(without(["0", "0"]), "ns") == said
}

## The growth that is ruled out is said beside the plot and in the full
## diagnostic, and is no pass.
expect {
	bound = "growth of n^1.3 or more is ruled out at these sizes"
	why = "between linear and n log n, and ${bound}, so the measured sizes do not settle it"
	page = growth_page("full", [("max_growth_declared", "Linear"), ("max_growth_over", "0"), ("max_growth_judged", "0"), ("growth_ruled_out", "1.3"), ("unsettled_reason", why)])
	target = [("target_id", "1"), ("kind", "bench_workload"), ("status", "verified"), ("trust_level", "caveat")]
	told = page.drop_if(|(key, _)| key == "target").append(("target", [target])).append(("notes", [[("note_id", "1"), ("target_id", "1"), ("severity", "caveat"), ("code", "max_growth_not_judged"), ("message", "The declared Linear limit was not judged against size: ${why}.")]]))
	top = Outcome.target(told, target)
	top.tone != Good and top.sentence.starts_with("Linear limit unresolved.") and Outcome.unchecked(told, target).any(|text| text.contains(bound)) and !BenchSuiteView.growth_line(told, "ns").contains("ruled out")
		and BenchSuiteView.limit_line(page, "ns").contains("rule out growth of n^1.3 or faster")
}

expect BenchSuiteView.format_measure(Ok(5762757), "cpu_ns") == BenchSuiteView.format_measure(Ok(5762757), "ns")

expect BenchSuiteView.stack_note([("unwind_samples", "10"), ("unwind_rooted", "5"), ("unwind_dropped", "0")]) == "Only 50.0% of the samples have a whole stack, so the shares of functions are lower bounds."
