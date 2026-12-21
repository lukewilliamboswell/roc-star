import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import DrawFuzz
import Fmt
import pf.Clipboard
import WitnessView
import Decode
import SliceUi
import SuiteLenses
import ReportTable

FuzzView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token, witness, finding| {
		progress = data.map(|d| Decode.rows(d, "progress"))
		goals = data.map(|d| Decode.rows(d, "goals"))
		frontier = data.map(|d| Decode.rows(d, "frontier"))
		findings = data.map(|d| Decode.rows(d, "findings"))
		regions = data.map(|d| Decode.rows(d, "regions"))
		is_trace = data.map(FuzzView.is_trace_target)
		trace_notes = data.map(|d| Decode.rows(d, "notes").keep_if(|n| ["trace_target", "trace_snapshot", "sync_mode"].contains(Decode.text(n, "code")) or Decode.text(n, "message").contains("snapshot")))
		# Findings can share an input or have no input. Keep their identity
		# separate from the witness selected on a goal or cost chart.
		selected = SliceUi.selected(findings, "finding_id", finding)
		shown = goals.map2(witness.signal(), FuzzView.chart_witness)
		target = data.map(|d| Decode.text(Decode.first(d, "target"), "name"))
		Engine.state(
			"",
			|lens| {
				document = data.lift()
				observations = progress.lift()
				discovered = goals.lift()
				costs = frontier.lift()
				failures = findings.lift()
				allocations = regions.lift()
				picked = selected.lift()
				saved = shown.lift()
				name = target.lift()
				key = token.lift()
				trace_flag = is_trace.lift()
				coverage = observations.map2(discovered, DrawFuzz.coverage)
				pin = discovered.map2(witness.signal(), |rs, id| if rs.any(|g| Decode.text(g, "witness_id") == id) { id } else { "" })
				lenses = ["Progress & worst cases", "Goals", "Memory & trace", "Failures"]
				current = lens.signal().map2(document, |choice, d| {
					if choice.is_empty() { FuzzView.initial_lens(d) } else { choice }
				})
				Html.div(
					"suite-discipline",
					[
						Engine.when(
							trace_flag,
							|| Html.div("banner info", [
								Engine.text("Trace target: replays recorded runs rather than fuzzing or profiling."),
								Engine.each(trace_notes.lift().map(|ns| Engine.Rows.distinct(ns, |n| Decode.text(n, "note_id"))), |note| Html.span_s(note.field(|n| " ${Decode.text(n, "message")}"), [Engine.class("muted")])),
							]),
							|| Engine.text(""),
						),
						SliceUi.evidence_strip({
							test_id: "fuzz-evidence-strip",
							items: document.map(FuzzView.evidence_items),
							links: document.map(Decode.related_links),
							token: key,
							empty_links_label: "",
						}),
						SuiteLenses.bar(lenses, current, lens, []),
						Engine.switch(
							current,
							lenses,
							|mode| match mode {
								"Goals" => Html.div(
									"suite-split-equal",
									[
										Html.section(
											"Required scenarios (goals)",
											"suite-panel",
											[
												Html.h2("Required scenarios (goals)", ""),
												Html.p("Goals are sorted with unreached and rarest scenarios first. Click a goal to inspect the first input that reached it.", "bench-section-note"),
												Engine.when(
													discovered.map(|rs| !rs.is_empty()),
													|| Html.div(
														"suite-lenses",
														[
															Chart.view("fuzz-goals", "Goal rarity", discovered.map2(saved, DrawFuzz.goals), |id| [witness.set(id)]),
															ReportTable.named(
																"Goals",
																[
																	FuzzView.col("display_name", "Goal"),
																	FuzzView.col("goal_kind_fmt", "Type"),
																	FuzzView.col("hits_fmt", "Inputs"),
																	FuzzView.col("reached_fmt", "Status"),
																	FuzzView.col("first_source", "First reached in"),
																	FuzzView.col("elapsed_fmt", "First reached at"),
																],
																discovered.map(|rs| rs.map(|r| {
																	raw_name = Decode.text(r, "name")
																	(display_name, is_crash) = FuzzView.parse_goal_name(raw_name)
																	goal_kind_fmt = if is_crash { "Crash contract" } else { "Goal" }
																	hits = Decode.uint(r, "hit_inputs")
																	reached_txt = if Decode.text(r, "reached") == "1" or hits > 0 { "Reached" } else { "Never reached" }
																	elapsed_txt = match Decode.number(r, "first_elapsed_ms") {
																		Ok(ms) => "${Fmt.fixed(ms / 1000, 2)} s"
																		Err(_) => "—"
																	}
																	r.concat([("display_name", display_name), ("goal_kind_fmt", goal_kind_fmt), ("hits_fmt", Fmt.grouped(hits)), ("reached_fmt", reached_txt), ("elapsed_fmt", elapsed_txt)])
																})),
															),
														],
													),
													|| Engine.text(""),
												),
												Engine.when(discovered.map(|rs| rs.is_empty()), || Html.p("No goals were declared.", "muted"), || Engine.text("")),
											],
										),
										Engine.when(
											saved.map(|n| !n.is_empty()),
											|| Html.div(
												"suite-panel",
												[
													WitnessView.view(key, saved),
													FuzzView.commands(saved, name, trace_flag, Engine.const("")),
												],
											),
											|| Engine.text(""),
										),
									],
								)
								"Memory & trace" => Html.div(
									"suite-lenses",
									[
										ReportTable.named(
											"Declared examples",
											[FuzzView.col("name", "Example"), FuzzView.col("outcome_fmt", "Outcome"), FuzzView.col("dur_fmt", "Run time"), FuzzView.col("rules_fmt", "Trace rules")],
											document.map(|d| Decode.rows(d, "examples").map(|r| {
												dur = match Decode.number(r, "duration_ms") { Ok(ms) => "${Fmt.fixed(ms, 2)} ms", Err(_) => "—" }
												rules = match Decode.text(r, "trace_rules_passed") { "1" => "Passed", "0" => "Failed", other => if other.is_empty() { "—" } else { other } }
												r.concat([("outcome_fmt", Decode.text(r, "outcome").replace_each("_", " ")), ("dur_fmt", dur), ("rules_fmt", rules)])
											})),
										),
										Engine.when(
											allocations.map(|rs| !rs.is_empty()),
											|| Html.section(
												"Allocation baselines",
												"suite-panel",
												[
													Html.h3("Peak live memory vs. baseline by region", ""),
													Html.p("Indented rows are nested inside the region above them. Vertical ticks mark the recorded baseline.", "bench-section-note"),
													Engine.each(
														allocations.map(|rs| Engine.Rows.distinct(rs.take_first(30).map(|r| (r, DrawFuzz.region_depth(rs, r))), |(r, _)| Decode.text(r, "region_id"))),
														|entry| Html.unsafe_html("div", [Engine.class("suite-bullet-row")], entry.field(|(r, d)| DrawFuzz.region_bullet(r, d))),
													),
												],
											),
											|| Engine.text(""),
										),
										ReportTable.named(
											"Region budgets",
											[
												FuzzView.col("name", "Region"),
												FuzzView.col("scope_kind", "Scope"),
												FuzzView.col("req_fmt", "Requested"),
												FuzzView.col("base_fmt", "Baseline"),
												FuzzView.col("status_fmt", "Baseline status"),
												FuzzView.col("observed_inputs", "Observed inputs"),
												FuzzView.col("sampled_inputs", "Retained samples"),
											],
											document.map(|d| Decode.rows(d, "regions").map(|r| {
												fmt_b = |k| match Decode.number(r, k) { Ok(n) => Fmt.unit(n, "bytes"), Err(_) => "—" }
												st = match Decode.text(r, "baseline_status") {
													"within" | "ok" => "Within baseline"
													"exceeded" | "regression" => "Exceeds baseline"
													"none" | "" => "No baseline"
													other => other.replace_each("_", " ")
												}
												r.concat([("req_fmt", fmt_b("requested_bytes")), ("base_fmt", fmt_b("baseline_requested_bytes")), ("status_fmt", st)])
											})),
										),
										Engine.when(
											document.map(|d| !Decode.rows(d, "trace_events").is_empty()),
											|| Html.div("suite-panel", [
												Chart.view("fuzz-trace-swimlane", "Trace event timeline", document.map(|d| DrawFuzz.trace_swimlane(Decode.rows(d, "trace_events"))), |_| []),
											]),
											|| Engine.text(""),
										),
										ReportTable.named("Trace events", [FuzzView.col("seq", "Step"), FuzzView.col("event_kind", "Kind"), FuzzView.col("region_name", "Region"), FuzzView.col("name", "Event")], document.map(|d| Decode.rows(d, "trace_events"))),
										ReportTable.named(
											"Trace rules",
											[FuzzView.col("region_name", "Region"), FuzzView.col("rule_kind", "Rule"), FuzzView.col("arg_a", "Event"), FuzzView.col("passed_fmt", "Result")],
											document.map(|d| Decode.rows(d, "trace_rules").map(|r| {
												p = match Decode.text(r, "passed") { "1" => "Passed", "0" => "Failed", other => other }
												r.append(("passed_fmt", p))
											})),
										),
									],
								)
								"Failures" => Engine.state(
									False,
									|show_orig| {
										picked_f = picked.lift()
										failures_f = failures.lift()
										key_f = key.lift()
										name_f = name.lift()
										trace_f = trace_flag.lift()
										active_witness = picked_f.map2(show_orig.signal(), FuzzView.finding_witness)
										has_both = picked_f.map(|r| {
											a = Decode.text(r, "witness_id")
											b = Decode.text(r, "minimized_witness_id")
											!a.is_empty() and !b.is_empty() and a != b
										})
										crash_info = picked_f.map(FuzzView.crash_card)
										Html.div(
											"suite-split-equal",
											[
												Engine.when(
													failures_f.map(|rs| !rs.is_empty()),
													|| Html.section(
														"Findings",
														"suite-panel",
														[
															Html.h2("Findings", ""),
															Html.p_s(picked_f.map(|r| "${Decode.text(r, "finding_kind").replace_each("_", " ")} · ${Decode.text(r, "message")}"), [Engine.class_s(picked_f.map(|r| if FuzzView.is_severe_finding(r) { "banner bad" } else { "banner warn" }))]),
															Engine.when(
																crash_info.map(|c| c.is_crash_contract),
																|| SliceUi.detail(
																	"Crash contract failure",
																	crash_info.map(|c| [("outcome", c.outcome), ("expected", c.expected), ("actual", c.actual)]),
																	[
																		FuzzView.col("outcome", "Outcome"),
																		FuzzView.col("expected", "Expected"),
																		FuzzView.col("actual", "Actual"),
																	],
																),
																|| Engine.text(""),
															),
															Engine.when(
																failures_f.map(|rs| rs.len() > 1),
																|| SliceUi.pick(failures_f, "finding_id", "message", "Finding evidence", finding),
																|| Engine.text(""),
															),
															Html.unsafe_html("div", [], picked_f.map(FuzzView.reduction)),
															SliceUi.detail(
																"Evidence and shrinking",
																picked_f.map(|r| {
																	fmt_b = |k| match Decode.number(r, k) { Ok(n) => Fmt.unit(n, "bytes"), Err(_) => "—" }
																	yn = |k| if Decode.text(r, k) == "1" { "Yes" } else if Decode.text(r, k) == "0" { "No" } else { Decode.text(r, k) }
																	r.concat([
																		("orig_fmt", fmt_b("original_bytes")),
																		("min_fmt", fmt_b("minimized_bytes")),
																		("cap_fmt", yn("input_captured")),
																		("tr_fmt", yn("trace_complete")),
																	])
																}),
																[
																	FuzzView.col("orig_fmt", "Original size"),
																	FuzzView.col("min_fmt", "Minimized size"),
																	FuzzView.col("shrink_steps", "Shrink steps"),
																	FuzzView.col("shrink_duration_ms", "Shrink time (ms)"),
																	FuzzView.col("cap_fmt", "Input captured"),
																	FuzzView.col("tr_fmt", "Complete trace"),
																	FuzzView.col("dropped_trace_events", "Dropped trace events"),
																],
															),
															Engine.when(picked_f.map(|r| !["", "[]"].contains(Decode.text(r, "breadcrumbs_json"))), || Html.pre_s(picked_f.map(|r| Decode.text(r, "breadcrumbs_json")), [Engine.class("suite-source")]), || Engine.text("")),
														],
													),
													|| Engine.text(""),
												),
												Engine.when(
													active_witness.map(|n| !n.is_empty()),
													|| Html.div(
														"suite-panel",
														[
															Engine.when(
																has_both,
																|| Html.div("bench-segment", [
																	Html.button("Minimized input", [Engine.class_s(show_orig.signal().map(|o| if !o { "active" } else { "" }))], show_orig.update(|_| False)),
																	Html.button("Original input", [Engine.class_s(show_orig.signal().map(|o| if o { "active" } else { "" }))], show_orig.update(|_| True)),
																]),
																|| Engine.text(""),
															),
															WitnessView.view(key_f, active_witness),
															FuzzView.commands(active_witness, name_f, trace_f, Engine.const("")),
														],
													),
													|| Engine.text(""),
												),
												Engine.when(picked_f.map(|r| !r.is_empty() and FuzzView.finding_witness(r, False).is_empty()), || Html.p("No input was saved for this finding.", "muted"), || Engine.text("")),
												Engine.when(failures_f.map(|rs| rs.is_empty()), || Html.p("No failures were recorded.", "muted"), || Engine.text("")),
											],
										)
									},
								)
								_ => Html.div(
									"suite-split-equal",
									[
										Html.section(
											"Coverage and rejected inputs over time",
											"suite-panel fuzz-progress-panel",
											[
												Html.h2("Coverage and rejected inputs over time", ""),
												Engine.when(
													observations.map(|rs| !rs.is_empty()),
													|| Html.div(
														"",
														[
															Engine.when(
																coverage.map(|plot| plot.hits.any(|hit| !hit.id.is_empty())),
																|| Html.p("Select a green diamond to inspect the input that first reached a goal.", "bench-section-note"),
																|| Engine.text(""),
															),
															Chart.view("fuzz-discovery", "Coverage discovery", coverage, |id| [witness.set(id)]),
															Engine.when(pin.map(|id| !id.is_empty()), || Html.div("suite-panel", [
																Html.h3("Goal input", ""),
																WitnessView.preview(key, pin),
																FuzzView.commands(pin, name, trace_flag, Engine.const("")),
															]), || Engine.text("")),
															Chart.view("fuzz-throughput", "Throughput by outcome", observations.map(DrawFuzz.rejections), |_| []),
															Html.div("suite-plot-legend", [
																Html.p("Accepted", "plot-key accepted"),
																Html.p("Rejected by property", "plot-key budget"),
																Html.p("Failed to decode", "plot-key worst"),
																Engine.when(observations.map(DrawFuzz.has_unclassified), || Html.p("Unclassified", "plot-key unclassified"), || Engine.text("")),
															]),
														],
													),
													|| Html.p("No fuzz progress samples were recorded.", "muted"),
												),
											],
										),
										Html.section(
											"Typical vs. worst-case cost by input size",
											"suite-panel fuzz-frontier-panel",
											[
												Html.h2("Typical vs. worst-case cost by input size", ""),
												Engine.when(
													costs.map(|rs| !rs.is_empty()),
													|| Engine.state(
														"",
														|fmetric| {
															f_costs = costs.lift()
															f_key = key.lift()
															f_name = name.lift()
															f_trace = trace_flag.lift()
															f_metrics = f_costs.map(FuzzView.frontier_metrics)
															chosen_metric = f_metrics.map2(fmetric.signal(), |ms, m| if ms.contains(m) { m } else { ms.first() ?? "" })
															metric_rows = f_costs.map2(chosen_metric, |rs, metric| rs.keep_if(|r| Decode.text(r, "metric") == metric))
															omitted_zero = metric_rows.map(|rs| rs.keep_if(|r| (Decode.number(r, "size_class_bytes") ?? 0) <= 0 or (Decode.number(r, "worst_value") ?? 0) <= 0).len())
															f_saved = metric_rows.map2(witness.signal(), FuzzView.frontier_witness)
															layout = { rows: metric_rows, metric: chosen_metric, sel: f_saved }.Engine.Signal.map(|v| FuzzView.frontier_plot(v.rows, v.metric, v.sel))
															Html.div(
																"",
																[
																	Html.p("Compares the typical (median) cost against the worst input seen at each size. Select a red ring to inspect its input.", "bench-section-note"),
																	Engine.when(
																		f_metrics.map(|ms| ms.len() > 1),
																		|| Html.div("toolbar", [
																			Html.span_s(Engine.const("Metric"), [Engine.class("muted")]),
																			Html.select(
																				Engine.const("Frontier metric"),
																				chosen_metric,
																				f_metrics.map(|xs| Engine.Rows.distinct(xs, |v| v)),
																				{ key: |v| v, label: Fmt.metric_label },
																				[],
																				fmetric.set_value(|s, ev| match ev { Chose(v) => v, NotOffered => s }),
																			),
																		]),
																		|| Engine.text(""),
																	),
																	Chart.view("fuzz-frontier", "Cost frontier", layout, |id| [witness.set(id)]),
																	Engine.when(
																		omitted_zero.map(|n| n > 0),
																		|| Html.p_s(omitted_zero.map(|n| "Note: ${Fmt.plural(n, "zero-byte or zero-cost input is", "zero-byte or zero-cost inputs are")} omitted from the log–log plot."), [Engine.class("muted")]),
																		|| Engine.text(""),
																	),
																	Html.div("suite-plot-legend", [
																		Html.p("Typical median", "plot-key shape-circle typical"),
																		Html.p("Worst observed", "plot-key shape-hollow worst"),
																		Html.p("Budget ceiling", "plot-key shape-triangle budget"),
																	]),
																	Engine.when(
																		f_saved.map(|n| !n.is_empty()),
																		|| Html.div(
																			"suite-panel",
																			[
																				WitnessView.view(f_key, f_saved),
																				FuzzView.commands(f_saved, f_name, f_trace, chosen_metric),
																			],
																		),
																		|| Engine.text(""),
																	),
																],
															)
														},
													),
													|| Html.p("No cost frontier was recorded.", "muted"),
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
	}

	is_trace_target : Decode.Slice -> Bool
	is_trace_target = |data| Decode.rows(data, "notes").any(|n| Decode.text(n, "code") == "trace_target")

	parse_goal_name : Str -> (Str, Bool)
	parse_goal_name = |name| match name.split_first("crash:") {
		Ok({ before, after }) if before.is_empty() and !after.is_empty() => (after, True)
		_ => (name, False)
	}

	is_severe_finding : Decode.Row -> Bool
	is_severe_finding = |r| {
		kind = Decode.text(r, "finding_kind")
		msg = Decode.text(r, "message")
		kind.contains("crash") or msg.contains("did not crash") or msg.contains("crash contract") or kind == "oom"
	}

	crash_card : Decode.Row -> { is_crash_contract : Bool, outcome : Str, expected : Str, actual : Str }
	crash_card = |r| {
		kind = Decode.text(r, "finding_kind")
		msg = Decode.text(r, "message")
		if msg.contains("did not crash") or msg.contains("expected crash") or kind == "crash_contract_failure" or kind == "missing_crash" {
			(expected, actual) = match msg.split_first("; actual:") {
				Ok({ before, after }) => (before.trim(), after.trim())
				Err(_) => (msg, if msg.contains("did not crash") { "Did not crash" } else { "See message above" })
			}
			{
				is_crash_contract: True,
				outcome: if msg.contains("did not crash") { "Did not crash" } else { "Crash message mismatch" },
				expected,
				actual,
			}
		} else {
			{ is_crash_contract: False, outcome: "", expected: "", actual: "" }
		}
	}

	evidence_items : Decode.Slice -> List(SliceUi.EvidenceItem)
	evidence_items = |data| {
		assurance = Decode.first(data, "assurance")
		progress = Decode.rows(data, "progress")
		last_tick = progress.last() ?? []
		examples = Decode.rows(data, "examples")
		goals = Decode.rows(data, "goals")
		findings = Decode.rows(data, "findings")
		frontier = Decode.rows(data, "frontier")
		trace_rules = Decode.rows(data, "trace_rules")
		is_trace = FuzzView.is_trace_target(data)
		attempted = match Decode.uint_opt(assurance, "fuzz_attempted") {
			Ok(n) => n
			Err(_) => Decode.uint(last_tick, "attempted")
		}
		accepted = match Decode.uint_opt(assurance, "fuzz_accepted") {
			Ok(n) => n
			Err(_) => Decode.uint(last_tick, "accepted")
		}
		examples_total = match Decode.uint_opt(assurance, "fuzz_examples_total") {
			Ok(n) => n
			Err(_) => examples.len()
		}
		accept_item = if is_trace {
			SliceUi.item("Mode", "Recorded trace replay", Neutral)
		} else if attempted > 0 {
			pct = match Decode.number(assurance, "fuzz_accepted_pct") {
				Ok(p) => p
				Err(_) => accepted.to_f64() * 100.0 / attempted.to_f64()
			}
			prop_rej = Decode.uint(last_tick, "property_rejected")
			dec_rej = Decode.uint(last_tick, "decode_rejected")
			tip = if prop_rej > 0 or dec_rej > 0 {
				"${Fmt.fixed(prop_rej.to_f64() * 100 / attempted.to_f64(), 1)}% property-rejected · ${Fmt.fixed(dec_rej.to_f64() * 100 / attempted.to_f64(), 1)}% decode-failed"
			} else {
				""
			}
			tone = if pct < 20.0 { Caution } else { Neutral }
			SliceUi.item_tip("Acceptance", "${Fmt.fixed(pct, 1)}% (${Fmt.grouped(accepted)}/${Fmt.grouped(attempted)})", tone, tip)
		} else if examples_total > 0 {
			SliceUi.item("Acceptance", "Examples only (${Fmt.grouped(examples_total)})", Neutral)
		} else {
			SliceUi.item("Acceptance", "No samples", Neutral)
		}
		g_total = match Decode.uint_opt(assurance, "fuzz_goals_total") {
			Ok(n) => n
			Err(_) => goals.len()
		}
		g_reached = match Decode.uint_opt(assurance, "fuzz_goals_reached") {
			Ok(n) => n
			Err(_) => goals.keep_if(|g| Decode.text(g, "reached") == "1" or Decode.uint(g, "hit_inputs") > 0).len()
		}
		goals_item = if g_total > 0 {
			SliceUi.item("Goals reached", "${g_reached.to_str()}/${g_total.to_str()}", if g_reached == g_total { Good } else { Caution })
		} else {
			SliceUi.item("Goals reached", "None", Neutral)
		}
		crash_goals = goals.keep_if(|g| FuzzView.parse_goal_name(Decode.text(g, "name")).1)
		crash_items = if crash_goals.is_empty() {
			[]
		} else {
			c_hit = crash_goals.keep_if(|g| Decode.text(g, "reached") == "1" or Decode.uint(g, "hit_inputs") > 0).len()
			[SliceUi.item("Crash contracts", "${c_hit.to_str()}/${crash_goals.len().to_str()}", if c_hit == crash_goals.len() { Good } else { Problem })]
		}
		retained = match Decode.uint_opt(assurance, "fuzz_retained_witnesses") {
			Ok(n) => n
			Err(_) => FuzzView.count_witnesses(examples, goals, findings, frontier)
		}
		witness_item = SliceUi.item("Retained witnesses", Fmt.grouped(retained), Neutral)
		tr_total = match Decode.uint_opt(assurance, "fuzz_trace_rules_total") {
			Ok(n) => n
			Err(_) => trace_rules.len()
		}
		tr_passed = match Decode.uint_opt(assurance, "fuzz_trace_rules_passed") {
			Ok(n) => n
			Err(_) => trace_rules.keep_if(|r| Decode.text(r, "passed") == "1").len()
		}
		trace_item = if tr_total > 0 {
			SliceUi.item("Trace rules", "${tr_passed.to_str()}/${tr_total.to_str()}", if tr_passed == tr_total { Good } else { Problem })
		} else {
			SliceUi.item("Trace rules", "None", Neutral)
		}
		[accept_item, goals_item].concat(crash_items).concat([witness_item, trace_item])
	}

	count_witnesses : List(Decode.Row), List(Decode.Row), List(Decode.Row), List(Decode.Row) -> U64
	count_witnesses = |examples, goals, findings, frontier| {
		add = |seen, id| if id.is_empty() { seen } else { seen.insert(id) }
		s1 = examples.fold(Set.empty(), |s, r| add(s, Decode.text(r, "witness_id")))
		s2 = goals.fold(s1, |s, r| add(s, Decode.text(r, "witness_id")))
		s3 = findings.fold(s2, |s, r| add(add(s, Decode.text(r, "witness_id")), Decode.text(r, "minimized_witness_id")))
		s4 = frontier.fold(s3, |s, r| add(s, Decode.text(r, "witness_id")))
		s4.len()
	}

	frontier_metrics : List(Decode.Row) -> List(Str)
	frontier_metrics = |rows| rows.fold([], |seen, r| {
		m = Decode.text(r, "metric")
		if m.is_empty() or seen.contains(m) { seen } else { seen.append(m) }
	})

	frontier_plot : List(Decode.Row), Str, Str -> Chart.Layout
	frontier_plot = |rows, metric, selected_witness| {
		m = if metric.is_empty() { Decode.text(rows.first() ?? [], "metric") } else { metric }
		points = rows.keep_if(|r| Decode.text(r, "metric") == m).fold([], |out, r| {
			size = Decode.number(r, "size_class_bytes") ?? 0
			size_lbl = Fmt.unit(size, "bytes")
			add_pt = |key, id_key, series, tag| match Decode.number(r, key) {
				Ok(v) => [{
					x: size,
					y: v,
					id: if id_key.is_empty() { "" } else { Decode.text(r, id_key) },
					label: "${size_lbl} · ${tag}: ${Fmt.metric_value(v, m)}",
					series,
				}]
				Err(_) => []
			}
			out.concat(add_pt("typical_median", "", 0, "Typical median"))
				.concat(add_pt("worst_value", "witness_id", 4, "Worst observed"))
				.concat(add_pt("budget_limit", "", 3, "Budget ceiling"))
		})
		Chart.layout_ext("fuzz-frontier", "Input size (bytes)", Fmt.metric_label(m), Log10, Lines, points, selected_witness, Err(NoCeiling))
	}

	reduction : Decode.Row -> Str
	reduction = |finding| {
		original = Decode.number(finding, "original_bytes") ?? 0
		remaining = match Decode.number(finding, "minimized_bytes") {
			Ok(bytes) => bytes
			Err(_) => return ""
		}
		if original <= 0 { return "" }
		if remaining >= original {
			return "<p class=\"muted\">Shrinking could not reduce the failing input below ${Fmt.xml(Fmt.unit(original, "bytes"))}.</p>"
		}
		share = ((original - remaining) / original).min(1).max(0)
		rem_w = ((remaining / original) * 360).max(4).min(360)
		label = "Shrunk from ${Fmt.unit(original, "bytes")} to ${Fmt.unit(remaining, "bytes")} (${Fmt.fixed(100 * share, 1)}% smaller)"
		"<svg class=\"suite-meter\" viewBox=\"0 0 360 44\" role=\"img\" aria-label=\"${Fmt.xml(label)}\"><text x=\"0\" y=\"12\" font-size=\"11\" fill=\"var(--ink)\">${Fmt.xml(label)}</text><rect y=\"18\" width=\"360\" height=\"8\" rx=\"2\" fill=\"var(--sel)\"/><rect y=\"30\" width=\"${Fmt.fixed(rem_w, 1)}\" height=\"8\" rx=\"2\" fill=\"var(--ok)\"/></svg>"
	}

	## A missing minimized size says nothing about whether shrinking ran.
	expect FuzzView.reduction([("original_bytes", "14")]).is_empty()

	## Take the reader to the first available evidence even when fuzzing
	## stopped before the first progress sample.
	initial_lens : Decode.Slice -> Str
	initial_lens = |d| {
		if !Decode.rows(d, "findings").is_empty() { return "Failures" }
		if Decode.rows(d, "progress").is_empty() and Decode.rows(d, "frontier").is_empty() {
			if !Decode.rows(d, "goals").is_empty() { return "Goals" }
			if !Decode.rows(d, "examples").is_empty() { return "Memory & trace" }
		}
		"Progress & worst cases"
	}

	## Examples-only runs open the recorded cases instead of two empty charts.
	expect {
		examples = [("examples", [[("name", "sample")]])]
		FuzzView.initial_lens(examples) == "Memory & trace"
			and FuzzView.initial_lens(examples.append(("findings", [[("finding_id", "1")]]))) == "Failures"
	}

	frontier_witness : List(Decode.Row), Str -> Str
	frontier_witness = |rows, choice| {
		plotted = rows.keep_if(|r| (Decode.number(r, "size_class_bytes") ?? 0) > 0 and (Decode.number(r, "worst_value") ?? 0) > 0 and !Decode.text(r, "witness_id").is_empty())
		if plotted.is_empty() {
			FuzzView.chart_witness(rows, choice)
		} else {
			FuzzView.chart_witness(plotted, choice)
		}
	}

	chart_witness : List(Decode.Row), Str -> Str
	chart_witness = |rows, choice| {
		ids = rows.map(|r| Decode.text(r, "witness_id")).drop_if(Str.is_empty)
		if ids.contains(choice) { choice } else { ids.first() ?? "" }
	}

	finding_witness : Decode.Row, Bool -> Str
	finding_witness = |r, show_original| {
		original = Decode.text(r, "witness_id")
		minimized = Decode.text(r, "minimized_witness_id")
		if minimized.is_empty() or (show_original and !original.is_empty()) { original } else { minimized }
	}

	## Chart selections cannot leak a replay input from another metric or goal.
	expect {
		rows = [[("witness_id", "")], [("witness_id", "23")], [("witness_id", "42")]]
		FuzzView.chart_witness(rows, "7") == "23" and FuzzView.chart_witness(rows, "42") == "42" and FuzzView.chart_witness([], "42").is_empty()
	}

	## Only the selected finding can provide an input for replay.
	expect {
		row = [("witness_id", "7"), ("minimized_witness_id", "2")]
		FuzzView.finding_witness(row, True) == "7" and FuzzView.finding_witness(row, False) == "2"
			and FuzzView.finding_witness([("witness_id", "7")], False) == "7" and FuzzView.finding_witness([], False).is_empty()
	}

	commands : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Bool), Signal(ctx, Str) -> Elem(ctx)
	commands = |witness, target, is_trace, cost_metric| Engine.remount_on(witness, || Engine.state({ box: Engine.outbox({}), notice: "", manual: "" }, |copied| {
		steps = { id: witness.lift(), name: target.lift(), metric: cost_metric.lift() }.Engine.Signal.map(|v| {
			input = "witness-${v.id}.bin"
			selector = if v.name.is_empty() { "" } else { " --target='${v.name.replace_each("'", "'\"'\"'")}'" }
			keep_cost = if v.metric.is_empty() { "" } else { " --keep-cost=${v.metric}" }
			{
				replay: "TARGET replay ${input}${selector}",
				minimize: "TARGET minimize ${input} minimized.bin${keep_cost}${selector}",
				retain: "TARGET retain ${input} --name=witness-${v.id} --output=retained${selector}",
			}
		})
		Html.div("suite-lenses", [
			Html.div("toolbar", [
				Html.button("Copy replay command", [], copied.update_by(steps, |s, cmd| { box: s.box.post(cmd.replay), notice: "", manual: "" })),
				Engine.when(
					is_trace.lift().map(|t| !t),
					|| Html.button("Copy minimize command", [], copied.update_by(steps, |s, cmd| { box: s.box.post(cmd.minimize), notice: "", manual: "" })),
					|| Engine.text(""),
				),
				Engine.when(
					is_trace.lift().map(|t| !t),
					|| Html.button("Copy retain command", [], copied.update_by(steps, |s, cmd| { box: s.box.post(cmd.retain), notice: "", manual: "" })),
					|| Engine.text(""),
				),
				Html.span_s(copied.signal().map(|s| s.notice), [Engine.class("muted"), Engine.attr("role", "status")]),
				Engine.when(copied.signal().map(|s| !s.manual.is_empty()), || Html.pre_s(copied.signal().map(|s| s.manual), [Engine.class("suite-source")]), || Engine.text("")),
				Engine.on_post(copied.signal().map(|s| s.box), |command| [Clipboard.text(command)], copied.on_result(|s, command, result| match result {
					Ok(_) => { ..s, notice: "Command copied.", manual: "" }
					Err(_) => { ..s, notice: "Copy blocked. Select the command below to copy it.", manual: command }
				})),
			]),
			Html.p("Replace TARGET with your built target binary path.", "muted"),
		])
	}))
}
