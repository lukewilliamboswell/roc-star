import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import ChartFrame
import Decode
import DrawFlame
import Fmt
import FuzzView
import Outcome
import CheckPage
import ProbeView
import ReportTable
import SliceUi
import SourcePane
import WitnessView

## One profile: what each saved input cost, which code the cost was in, and
## the source of that code.
ProfileView := [].{
	col = ReportTable.column
	# Where the cost went is the question; the inputs say what was run.
	tabs = ["Stacks & source", "Inputs"]

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, U64), Engine.Cell(st, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), CheckPage.Kept(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token_, probe, input, source, focus, kept| {
		everything : List(Str)
		everything = []
		Engine.state(
			everything,
			|chosen_| Engine.state(
				ProbeView.blank,
				|measuring| {
					chosen = chosen_.lift()
					document = data.lift().lift()
					token = token_.lift().lift()
					offered = measuring.signal().map(|s| ProbeView.enabled(s.data))
					items = document.map(|d| Decode.rows(d, "inputs"))
					subject = document.map(Decode.subject)
					# Inputs chosen in another profile are not in this one.
					picked = chosen.signal().map2(items, |ids, rows| ids.keep_if(|id| rows.any(|r| Decode.text(r, "input_id") == id)))
					visible = items.map2(picked, ProfileView.only)
					selection = SliceUi.selected(visible, "input_id", input)
					probe_inputs = { selection, visible, all: picked.map(|ids| ids.is_empty()) }.Engine.Signal.map(
						|r| (
							if r.all {
								[r.selection]
							} else {
								r.visible
							}
						).map(|row| Decode.uint(row, "witness_id")).keep_if(|id| id > 0),
					)
					target = document.map(|d| Decode.first(d, "target"))
					target_id = target.map(|r| Decode.uint(r, "target_id"))
					functions = document.map(ProfileView.app_functions)
					has_inputs = items.map(|rs| !rs.is_empty())
					has_stacks = document.map(|d| !ProfileView.series_keys(d).is_empty())
					CheckPage.body({
						data: document,
						token,
						kept,
						row: target,
						evidence_title: Engine.const("Where the time and memory went"),
						has_figure: Engine.const(False),
						caption: Engine.const(""),
						figure: [],
						evidence: [
							CheckPage.failing(document, token, kept.ahead),
							Engine.when(
								has_inputs.map2(has_stacks, |some_inputs, some_stacks| !some_inputs and !some_stacks),
								|| Engine.element("p", [Engine.test_id("profile-nothing")], [Engine.text_s(document.map(|d| if (ProfileView.stopped_at_once(d)) "" else ProfileView.nothing(d)))]),
								|| Engine.when(
									has_inputs,
									|| ProfileView.panes({ token, items, visible, selection, chosen, document, input, offered }, subject, source, focus),
									# What was sampled before the profile stopped is still of use.
									|| ProfileView.stacks(document, token, source.state(), focus),
								),
							),
						],
						subjects: Engine.const([]),
						advice: document.map(ProfileView.advice),
						# Inputs can be chosen in a tab and in the table below, and the
						# one button for them is between the two.
						next: [
							Engine.when(
								picked.map(|ids| !ids.is_empty()),
								|| Html.div(
									"toolbar",
									[
										Html.span_s(picked.map(|ids| "${Fmt.plural(ids.len(), "input", "inputs")} selected"), [Engine.class("muted")]),
										Html.button("Clear selection", [], chosen.update(|_| [])),
									],
								),
								|| Engine.text(""),
							),
							ProbeView.profile(measuring, token, target_id, probe_inputs, probe.lift().lift()),
						],
						details: [
							{
								id: "inputs",
								label: "Saved inputs table",
								hidden: items.map(|rs| rs.is_empty()),
								body: || Html.div(
									"",
									[
										Engine.when(offered.map2(items, |can, rs| can and rs.len() > 1), || ProfileView.tick_list(items, chosen), || Engine.text("")),
										ProfileView.input_table(items),
									],
								),
							},
							{ id: "coverage", label: "Function coverage", hidden: functions.map(|rs| rs.is_empty()), body: || ReportTable.named(Called("Function coverage"), [ProfileView.col("name", "Function"), ProfileView.col("module", "Module"), ProfileView.col("line", "Line"), ProfileView.col("edges_hit", "Branches run"), ProfileView.col("edges_total", "Branches")], functions) },
						],
					})
				},
			),
		)
	}

	## The same choice as a drag across the plot, for the keyboard.
	tick_list : Signal(ctx, List(Decode.Row)), Engine.State(ctx, List(Str)) -> Elem(ctx)
	tick_list = |items, chosen| Engine.element(
		"fieldset",
		[Engine.class("suite-ticks"), Engine.test_id("profile-ticks")],
		[
			Engine.element("legend", [], [Engine.text("Inputs to profile again")]),
			Engine.each(
				items.map(|rs| Engine.Rows.distinct(rs, |r| Decode.text(r, "input_id"))),
				|r| {
					row = r.item()
					id = row.map(|v| Decode.text(v, "input_id"))
					name = row.map(ProfileView.input_name)
					Engine.element(
						"label",
						[Engine.class("check")],
						[
							Html.checkbox(
								name,
								chosen.signal().lift_row().map2(id, |ids, one| ids.contains(one)),
								[],
								chosen.lift_row().set_value_by(id, |ids, one, on| if (on) ids.drop_if(|other| other == one).append(one) else ids.drop_if(|other| other == one)),
							),
							Engine.text(" "),
							Engine.text_s(name),
						],
					)
				},
			),
		],
	)

	## A crash before the first cost. The limits of the page say that nothing
	## was measured, so the evidence does not say it again.
	stopped_at_once : Decode.Slice -> Bool
	stopped_at_once = |d| {
		row = Decode.first(d, "target")
		Outcome.measured_nothing(d, row) and Decode.text(row, "failure_reason").starts_with("Not profiled: an input crashed")
	}

	## A profile that an input stopped cannot be measured until that is decided.
	## An older recording does not say in a fixed form what stopped it.
	advice : Decode.Slice -> Str
	advice = |d| {
		row = Decode.first(d, "target")
		start = if ProfileView.stopped_at_once(d) {
			FuzzView.on_crash("this input")
		} else if Outcome.measured_nothing(d, row) and Outcome.target(d, row).is == Stopped {
			"Look at what stopped this target before you measure again."
		} else {
			return ""
		}
		name = Decode.text(row, "name")
		failed = Decode.rows(d, "peers").find_first(|r| Outcome.kind_of(d, r) == "fuzz" and Outcome.target(d, r).is == Failed and Decode.text(r, "name") == name) ?? []
		if failed.is_empty() {
			start
		} else {
			"${start} The fuzz target of the same name, ${Outcome.numbered(failed)}, failed too."
		}
	}

	expect {
		target = |id, kind, status| [("target_id", id), ("name", "a"), ("kind", kind), ("status", status), ("failure_reason", "Not profiled: an input crashed with \"x\"")]
		page = |peers| ProfileView.advice([("run_meta", [[("status", "ok")]]), ("target", [target("20", "profile", "error")]), ("inputs", []), ("peers", peers)])
		page([target("11", "fuzz", "finding")]).ends_with("Target 11, failed too.") and page([target("11", "fuzz", "verified")]).ends_with("as expected.")
	}

	expect {
		page = |status, cause| ProfileView.advice([("run_meta", [[("status", "ok")]]), ("target", [[("target_id", "19"), ("name", "a"), ("kind", "profile"), ("status", status), ("stopped_by", cause), ("summary_line", "[roc crashed] LET needs a name")]]), ("inputs", [])])
		page("error", "").starts_with("Look at what stopped") and page("error", "interrupted").is_empty() and page("verified", "").is_empty()
	}

	## Why there is nothing to show. The top of the page says what ended the
	## profile.
	nothing : Decode.Slice -> Str
	nothing = |d| match Outcome.status_of(d, Decode.first(d, "target")) {
		"error" | "finding" => "Profiling stopped before it recorded any cost."
		"going" | "waiting" | "pending" | "running" => "No input has been measured yet."
		_ => "The recording holds no measurements of this profile."
	}

	expect ProfileView.nothing([("run_meta", [[("status", "ok")]]), ("target", [[("target_id", "1"), ("kind", "profile"), ("status", "error")]])]).starts_with("Profiling stopped")

	panes : ProfileView.Inputs(ctx, st), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	panes = |p, subject, source, focus| Engine.state(
		{ of: "", name: "" },
		|lens| {
			first = p.document.map(|d| if (ProfileView.series_keys(d).is_empty()) "Inputs" else "Stacks & source")
			shown = { l: lens.signal(), id: subject.lift(), first: first.lift() }.Engine.Signal.map(|v| if (v.l.of == v.id) v.l.name else v.first)
			Html.div(
				"suite-lenses",
				[
					Html.div(
						"tabs",
						ProfileView.tabs.map(
							|label| Html.button(
								label,
								[
									Engine.class_s(
										shown.map(
											|now| if now == label {
												"tab active"
											} else {
												"tab"
											},
										),
									),
									Engine.attr_s(
										"aria-pressed",
										shown.map(
											|now| if now == label {
												"true"
											} else {
												"false"
											},
										),
									),
								],
								lens.update_by(subject.lift(), |_, of| { of, name: label }),
							),
						),
					),
					Engine.switch(
						shown,
						ProfileView.tabs,
						|pane| if pane == "Inputs" {
							ProfileView.inputs({ token: p.token.lift(), items: p.items.lift(), visible: p.visible.lift(), selection: p.selection.lift(), chosen: p.chosen.lift(), document: p.document.lift(), input: p.input, offered: p.offered.lift() })
						} else {
							ProfileView.stacks(p.document.lift(), p.token.lift(), source.state(), focus)
						},
					),
				],
			)
		},
	)

	# ------------------------------------------------------------- the inputs

	Inputs(ctx, st) : {
		token : Signal(ctx, Str),
		items : Signal(ctx, List(Decode.Row)),
		visible : Signal(ctx, List(Decode.Row)),
		selection : Signal(ctx, Decode.Row),
		chosen : Engine.State(ctx, List(Str)),
		document : Signal(ctx, Decode.Slice),
		input : Engine.Cell(st, Str),

		## Whether this server can measure.
		offered : Signal(ctx, Bool),
	}

	inputs : ProfileView.Inputs(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	inputs = |p| {
		many = p.items.map(|rs| rs.len() > 1)
		Html.div_attrs(
			[
				Engine.class_s(
					many.map(
						|yes| if yes {
							"bench-split-main"
						} else {
							"suite-lenses"
						},
					),
				),
			],
			[
				# One input has no distribution to draw and nothing to choose.
				Engine.when(many, || ProfileView.cost_plot(p), || Engine.text("")),
				Html.div(
					"suite-panel suite-profile-selected",
					[
						Engine.element(
							"h3",
							[],
							[
								Engine.text_s(
									p.selection.map(
										|r| if r.is_empty() {
											"No input was recorded"
										} else {
											ProfileView.input_name(r)
										},
									),
								),
							],
						),
						CheckPage.facts(p.selection.map(ProfileView.input_facts)),
						WitnessView.preview(p.document, p.token, p.selection.map(|r| Decode.text(r, "witness_id"))),
						Engine.when(p.visible.map(|rs| rs.len() > 1), || SliceUi.pick(p.visible.map(|rs| rs.map(|r| r.append(("choice", ProfileView.input_name(r))))), "input_id", "choice", "Saved input", p.input), || Engine.text("")),
					],
				),
			],
		)
	}

	cost_plot : ProfileView.Inputs(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	cost_plot = |p| Engine.state(
		{ of: "", scale: "Per byte", metric: "ns_median" },
		|look| {
			now = look.signal().map2(
				p.document.lift().map(Decode.subject),
				|s, id| if s.of == id {
					s
				} else {
					{ of: id, scale: "Per byte", metric: "ns_median" }
				},
			)
			items = p.items.lift()
			chosen = p.chosen.lift()
			offered = items.map(ProfileView.available_metrics)
			metric = offered.map2(
				now,
				|ms, s| if ms.contains(s.metric) {
					s.metric
				} else {
					ms.first() ?? "ns_median"
				},
			)
			frame = { items, scale: now.map(|s| s.scale), metric, id: p.selection.lift().map(|r| Decode.text(r, "input_id")) }.Engine.Signal.map(|v| ProfileView.scatter(v.items, v.scale, v.metric, v.id))
			Html.section(
				"Input cost",
				"suite-panel suite-input-cost",
				[
					Html.div(
						"bench-section-head",
						[
							Engine.element("h3", [], [Engine.text_s(items.map(|rs| "Cost of ${Fmt.plural(rs.len(), "saved input", "saved inputs")}"))]),
							Html.div(
								"toolbar",
								[
									Engine.when(
										offered.map(|ms| ms.len() > 1),
										|| Html.select(
											Engine.const("Profile metric"),
											metric,
											offered.map(|xs| Engine.Rows.distinct(xs, |k| k)),
											{ key: |k| k, label: Fmt.metric_label },
											[],
											look.set_value_by(
												now,
												|_, st, ev| match ev {
													Chose(k) => { ..st, metric: k }
													NotOffered => st
												},
											),
										),
										|| Engine.text(""),
									),
									Html.div(
										"bench-segment",
										["Per byte", "Log–log", "Linear"].map(
											|name| Html.button(
												name,
												[
													Engine.class_s(
														now.map(
															|st| if st.scale == name {
																"active"
															} else {
																""
															},
														),
													),
													Engine.attr_s(
														"aria-pressed",
														now.map(
															|st| if st.scale == name {
																"true"
															} else {
																"false"
															},
														),
													),
												],
												look.update_by(now, |_, st| { ..st, scale: name }),
											),
										),
									),
								],
							),
						],
					),
					ChartFrame.brushed("profile-inputs", "Input cost by size", frame, p.offered.lift(), chosen, |id| [p.input.set(id)]),
					Html.p_s(
						p.offered.lift().map(
							|can| if can {
								"Select a point to see its input. To profile several again, drag across them, or tick them in the saved inputs table. The button is under What to do next."
							} else {
								"Select a point to see its input."
							},
						),
						[Engine.class("check-note")],
					),
				],
			)
		},
	)

	only : List(Decode.Row), List(Str) -> List(Decode.Row)
	only = |rows, ids| if ids.is_empty() {
		rows
	} else {
		rows.keep_if(|r| ids.contains(Decode.text(r, "input_id")))
	}

	## A corpus file's name is a hash in a directory that no longer exists;
	## its first digits identify it. A second measurement says so.
	input_name : Decode.Row -> Str
	input_name = |row| {
		name = Decode.text(row, "name")
		file = name.replace_each("\\", "/").split_on("/").last() ?? name
		is_hash = file.count_utf8_bytes() >= 32 and file.to_utf8().all(|b| (b >= '0' and b <= '9') or (b >= 'a' and b <= 'f'))
		short = if is_hash {
			"corpus ${Str.from_utf8_lossy(file.to_utf8().take_first(8))}"
		} else if name.replace_each("\\", "/").contains("/worst-witnesses/") {
			# A costly input that a fuzz check saved, under a temporary folder.
			"worst case ${file.drop_suffix(".bin")}"
		} else {
			name
		}
		seq = Decode.uint(row, "probe_seq")
		if seq > 0 {
			"${short} · repeat ${seq.to_str()}"
		} else {
			short
		}
	}

	## A figure that was not recorded is left out. The cost per byte divides
	## by the stored bytes, not by the length of the text that is shown.
	input_facts : Decode.Row -> List((Str, Str))
	input_facts = |row| {
		value = |key, kind| Decode.number(row, key).map_ok(|n| Fmt.unit(n, kind)) ?? ""
		bytes = Decode.uint(row, "byte_len")
		per_byte = match Decode.number(row, "ns_median") {
			Ok(ns) if bytes > 0 => "${Fmt.unit(ns, "ns")} ÷ ${Fmt.plural(bytes, "stored byte", "stored bytes")} = ${Fmt.unit(ns / bytes.to_f64(), "ns")}"
			_ => ""
		}
		[
			("Median time", value("ns_median", "ns")),
			("Middle half of the runs", "within ${value("ns_iqr", "ns")}"),
			("Time per byte", per_byte),
			("Instructions", Decode.number(row, "insns_median").map_ok(Fmt.compact) ?? ""),
			("Allocated", value("alloc_bytes", "bytes")),
			("Peak live bytes", value("peak_live_bytes", "bytes")),
		].map(|(label, text)| (label, if (text == "within ") "" else text)).drop_if(|(_, text)| text.is_empty())
	}

	expect ProfileView.input_facts([("byte_len", "20"), ("ns_median", "538")]) == [("Median time", "538 ns"), ("Time per byte", "538 ns ÷ 20 stored bytes = 26.9 ns")]
	expect ProfileView.input_facts([("byte_len", "0"), ("ns_median", "90")]) == [("Median time", "90 ns")]

	input_table : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	input_table = |items| ReportTable.named(
		Called("Saved inputs"),
		[
			ProfileView.col("short", "Input"),
			ProfileView.col("origin_fmt", "Origin"),
			ProfileView.col("bytes_fmt", "Stored size"),
			ProfileView.col("ns_fmt", "Median time"),
			ProfileView.col("insns_fmt", "Instructions"),
			ProfileView.col("alloc_fmt", "Allocated"),
		],
		items.map(
			|rs| rs.map(
				|r| {
					value = |k, unit| Decode.number(r, k).map_ok(|n| Fmt.unit(n, unit)) ?? "—"
					r.concat([
						("short", ProfileView.input_name(r)),
						("origin_fmt", ProfileView.origin(r).label),
						("bytes_fmt", value("byte_len", "bytes")),
						("ns_fmt", value("ns_median", "ns")),
						("insns_fmt", Decode.number(r, "insns_median").map_ok(Fmt.compact) ?? "—"),
						("alloc_fmt", value("alloc_bytes", "bytes")),
					])
				},
			),
		),
	)

	available_metrics : List(Decode.Row) -> List(Str)
	available_metrics = |items| ["ns_median", "insns_median", "alloc_bytes", "peak_live_bytes"].keep_if(|k| items.any(|r| Decode.number(r, k).is_ok()))

	## Where an input came from, and the series that draws it.
	origin : Decode.Row -> { label : Str, series : U64 }
	origin = |row| match Decode.text(row, "source_kind") {
		"example" => { label: "Example", series: 0 }
		"worst_witness" => { label: "Worst case found", series: 4 }
		"corpus_rejected" => { label: "Rejected corpus input", series: 3 }
		"corpus_accepted" | "corpus" => { label: "Corpus input", series: 1 }
		other => {
			label: if other.is_empty() {
				"Origin not recorded"
			} else {
				other.replace_each("_", " ")
			},
			series: 6,
		}
	}

	scatter : List(Decode.Row), Str, Str, Str -> Chart.Layout
	scatter = |items, mode, metric, selected_id| {
		scale = match mode {
			"Per byte" => NormalizedPerX
			"Log–log" => Log10
			_ => Linear
		}
		series_of = |r| if Decode.uint(r, "probe_seq") > 0 {
			{ label: "Repeated measurement", series: 2 }
		} else {
			ProfileView.origin(r)
		}
		# An example is often a corpus input too, so examples are drawn on top.
		(others, examples) = (items.keep_if(|r| Decode.text(r, "source_kind") != "example"), items.keep_if(|r| Decode.text(r, "source_kind") == "example"))
		drawn = others.concat(examples).keep_if(|r| Decode.number(r, "byte_len").is_ok() and Decode.number(r, metric).is_ok())
		points = drawn.map(
			|r| {
				size = Decode.number(r, "byte_len") ?? 0
				cost = Decode.number(r, metric) ?? 0
				per_byte = if size > 0 {
					" · ${Fmt.metric_value(cost / size, metric)} per byte"
				} else {
					""
				}
				{
					x: size,
					y: cost,
					id: Decode.text(r, "input_id"),
					label: "${ProfileView.input_name(r)} (${ProfileView.origin(r).label}) · ${Fmt.unit(size, "bytes")} · ${Fmt.metric_value(cost, metric)}${per_byte}",
					series: series_of(r).series,
				}
			},
		)
		y_label = if scale == NormalizedPerX {
			"${Fmt.metric_label(metric)} / byte"
		} else {
			Fmt.metric_label(metric)
		}
		keys = drawn.map(series_of).fold(
			[],
			|out, s| if out.any(|k| k.label == s.label) {
				out
			} else {
				out.append(Chart.key(s.label, s.series))
			},
		)
		frame = Chart.layout_ext("profile-inputs", "Stored input size (bytes)", y_label, scale, Dots, points, selected_id, Err(NoCeiling))
		if frame.marks.is_empty() {
			frame
		} else {
			{ ..frame, keys }
		}
	}

	# --------------------------------------------------- the stacks and source

	## The graph and the source each take a good part of a tenth of a second in a
	## large profile. The page answers first, and each is made in a turn of its
	## own, the graph before what stands below it, which is not shown until then.
	stacks : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.State(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	stacks = |document, token, source, focus| Engine.remount_on(
		# The next target can come so fast that this stays: it starts again too.
		document.map(|d| Decode.text(Decode.first(d, "target"), "target_id")),
		|| Engine.state(
			0.U64,
			|made| Html.div(
				"suite-lenses",
				[
					Engine.watch(made.signal(), |n| if (n < 2) [Engine.timer(0)] else [], made.on_result(|n, _, _| n + 1)),
					ProfileView.stack_graph(document.lift(), made.signal().map(|n| n > 0), focus),
					Engine.when(made.signal().map(|n| n > 1), || ProfileView.stack_source(document.lift(), token.lift(), source.lift(), focus), || Html.div("suite-panel later-source", [Html.h3("What each line cost", "")])),
				],
			),
		),
	)

	stack_graph : Signal(ctx, Decode.Slice), Signal(ctx, Bool), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	stack_graph = |document, ready, focus| {
		keys = document.map(ProfileView.series_keys)
		Engine.when(
			keys.map(|ks| ks.is_empty()),
			|| Html.p("No stacks were recorded for this profile, so its cost cannot be split by function.", "muted"),
			|| Engine.state(
				"",
				|series| {
					offered = keys.lift()
					displayed = offered.map2(series.signal(), ProfileView.series_shown)
					Html.section(
						"Profile stacks",
						"suite-panel check-figure",
						[
							Html.div(
								"bench-section-head",
								[
									Html.h3("Cost by call stack", ""),
									Html.select(
										Engine.const("Profile series"),
										displayed,
										offered.map(|xs| Engine.Rows.distinct(xs, |s| s)),
										{ key: |s| s, label: ProfileView.series_label },
										[],
										series.set_value(
											|held, change| match change {
												Chose(value) => value
												NotOffered => held
											},
										),
									),
								],
							),
							Html.div("", [Html.p_s(document.lift().map2(displayed, ProfileView.coverage), [Engine.class("check-note"), Engine.test_id("profile-coverage")])]),
							Engine.when(ready.lift(), || DrawFlame.bench_graph(document.lift(), displayed, focus), || Html.div("later-graph", [])),
						],
					)
				},
			),
		)
	}

	stack_source : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.State(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	stack_source = |document, token, source, focus| {
		frames = document.map(|d| Decode.rows(d, "frames").keep_if(|r| Decode.text(r, "kind") == "roc"))
		choices = frames.map(DrawFlame.choices)
		current = { frames, choices, focus: focus.signal() }.Engine.Signal.map(|v| DrawFlame.choice_id(v.frames, v.choices, v.focus))
		Engine.when(
			document.map(|d| Decode.rows(d, "sources").is_empty()),
			|| Html.p_s(document.map(SourcePane.no_source), [Engine.class("muted"), Engine.test_id("no-source")]),
			|| Html.div(
				"suite-panel",
				[
					Html.h3("What each line cost", ""),
					SliceUi.pick_with(choices, "frame_id", "choice", "Function", current, focus),
					SourcePane.browse({
						uid: "profile-source",
						token,
						data: document,
						stacks: document.map(|d| { cpu: { doc: d, name: ProfileView.cpu_series(d) }, bytes: { doc: d, name: "alloc_bytes" }, lead: Cpu }),
						focus: focus.signal(),
						picked: source,
					}),
				],
			),
		)
	}

	series_keys : Decode.Slice -> List(Str)
	series_keys = |data| Decode.rows(data, "weights").fold(
		[],
		|xs, r| {
			key = Decode.text(r, "series")
			if xs.contains(key) {
				xs
			} else {
				xs.append(key)
			}
		},
	)

	## The build is the same for both CPU series. One leaves out the samples
	## that landed inside the fuzzing instrumentation.
	series_label : Str -> Str
	series_label = |key| match key {
		"cpu" => "CPU, all samples"
		"cpu_uninstrumented" => "CPU, instrumentation left out"
		_ => Fmt.metric_label(key)
	}

	## How complete the stacks of one series are. A share that was measured
	## for other samples is named as theirs.
	coverage : Decode.Slice, Str -> Str
	coverage = |data, series| {
		told = Decode.rows(data, "notes").map(|n| Decode.text(n, "message"))
		between = |before, after| told.keep_oks(
			|text| match text.split_first(before) {
				Ok({ before: "", after: rest }) => rest.split_first(after).map_ok(|p| p.before).map_err(|_| Missing)
				_ => Err(Missing)
			},
		).first().map_err(|_| Missing)
		bounds = "Function shares are lower bounds."
		if series.starts_with("cpu") {
			rate = between("cpu: ", "% of stacks rooted") ?? (between("Only ", "% of the CPU samples") ?? "")
			said = if rate.is_empty() {
				"How many CPU samples have a whole stack was not recorded."
			} else {
				whole = (F64.from_str(rate) ?? 0) >= 98
				"${rate}% of ${
					if series == "cpu" {
						"CPU samples"
					} else {
						"all CPU samples"
					}
				} reached the Roc entry point.${
					if whole {
						""
					} else {
						" ${bounds}"
					}
				}"
			}
			if series == "cpu" {
				said
			} else {
				"The build had fuzzing instrumentation, and this series leaves out the samples inside it. ${said}${
					if rate.is_empty() {
						""
					} else {
						" The rate for this series alone was not recorded."
					}
				}"
			}
		} else {
			unit = if series.contains("bytes") {
				" The rate by bytes was not recorded."
			} else {
				""
			}
			match between("Only ", "% of the allocations") {
				Ok(rate) => "${rate}% of allocation calls reached the Roc entry point. ${bounds}${unit}"
				Err(_) => match between("allocations: ", " stacks did not reach") {
					Ok(count) => "${count} allocation ${
						if count == "1" {
							"stack"
						} else {
							"stacks"
						}
					} did not reach the Roc entry point. ${bounds}"
					Err(_) => if told.any(|text| text.starts_with("allocations: ")) {
						"The recording notes no incomplete allocation stack."
					} else {
						"How many allocations have a whole stack was not recorded."
					}
				}
			}
		}
	}

	## No series borrows the rate of another one.
	expect {
		note = |text| [("target_id", "21"), ("message", text)]
		data = [("notes", [note("cpu: 62.2% of stacks rooted at the Roc entry point roc_star_run; 62.2% of unwinds"), note("Only 62% of the CPU samples have a stack"), note("Only 50% of the allocations have a stack")])]
		said = |series| ProfileView.coverage(data, series)
		said("cpu") == "62.2% of CPU samples reached the Roc entry point. Function shares are lower bounds."
			and said("cpu_uninstrumented").ends_with("The rate for this series alone was not recorded.")
			and said("allocs") == "50% of allocation calls reached the Roc entry point. Function shares are lower bounds."
			and said("alloc_bytes").ends_with("The rate by bytes was not recorded.")
			and ProfileView.coverage([], "cpu").contains("not recorded")
			and ProfileView.coverage([("notes", [note("allocations: 2 stacks did not reach the host boundary")])], "allocs").starts_with("2 allocation stacks")
			and !ProfileView.coverage([("notes", [note("cpu: 99.9% of stacks rooted at x")])], "cpu").contains("lower bounds")
	}

	## Samples from the run without coverage counters show the real cost, so
	## they come first.
	series_shown : List(Str), Str -> Str
	series_shown = |keys, wanted| [wanted, "cpu_uninstrumented", "cpu"].find_first(|k| !k.is_empty() and keys.contains(k)) ?? (keys.first() ?? "")

	cpu_series : Decode.Slice -> Str
	cpu_series = |data| if ProfileView.series_keys(data).contains("cpu_uninstrumented") {
		"cpu_uninstrumented"
	} else {
		"cpu"
	}

	## Coverage of the reader's own code.
	app_functions : Decode.Slice -> List(Decode.Row)
	app_functions = |data| {
		frames = Dict.from_list(Decode.rows(data, "frames").map(|r| (Decode.text(r, "frame_id"), r)))
		Decode.rows(data, "functions").fold(
			[],
			|rs, r| {
				f = frames.get(Decode.text(r, "frame_id")) ?? []
				if Decode.text(f, "kind") == "roc" {
					rs.append(r.concat(f))
				} else {
					rs
				}
			},
		)
	}
}

expect ProfileView.input_name([("name", "roc-star-suite-5ec92a/corpus-00b1\\3111fa64bbd842693f0627f536f0d9bcfe443c27")]) == "corpus 3111fa64"
expect ProfileView.input_name([("name", "example/every goal"), ("probe_seq", "1")]) == "example/every goal · repeat 1"

## A repeated measurement has its own symbol, and the legend lists only what
## is drawn.
expect {
	row = |id, kind, seq| [("input_id", id), ("name", id), ("source_kind", kind), ("probe_seq", seq), ("byte_len", "8"), ("ns_median", "90")]
	frame = ProfileView.scatter([row("1", "example", "0"), row("2", "example", "1")], "Linear", "ns_median", "")
	frame.keys.map(|k| k.label) == ["Example", "Repeated measurement"] and frame.keys.map(|k| k.symbol) == [Dot, Diamond]
}

expect ProfileView.series_shown(["cpu", "cpu_uninstrumented"], "") == "cpu_uninstrumented"
expect ProfileView.series_shown(["alloc_bytes"], "cpu") == "alloc_bytes"

expect ProfileView.input_name([("name", "roc-star-suite-bd49cd/4\\worst-witnesses\\12.bin")]) == "worst case 12"
