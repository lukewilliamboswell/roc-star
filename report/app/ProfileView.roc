import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import ChartFrame
import Decode
import DrawFlame
import Fmt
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
	tabs = ["Inputs", "Stacks & source"]

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, U64), Engine.Cell(st, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), CheckPage.Kept(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token_, probe, input, source, focus, kept| {
		everything : List(Str)
		everything = []
		Engine.state(
			everything,
			|chosen| {
				document = data.lift()
				token = token_.lift()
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
				functions = document.map(ProfileView.app_functions)
				CheckPage.body({
					data: document,
					token,
					kept,
					row: target,
					evidence_title: Engine.const("Where the time and memory went"),
					evidence: [
						Engine.state(
							{ of: "", name: "Inputs" },
							|lens| {
								shown = lens.signal().map2(
									subject.lift(),
									|l, id| if l.of == id {
										l.name
									} else {
										"Inputs"
									},
								)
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
												ProfileView.inputs({ token: token.lift(), items: items.lift(), visible: visible.lift(), selection: selection.lift(), chosen: chosen.lift(), picked: picked.lift(), document: document.lift(), input })
											} else {
												ProfileView.stacks(document.lift(), token.lift(), source.state(), focus)
											},
										),
									],
								)
							},
						),
					],
					subjects: Engine.const([]),
					next: [ProbeView.profile(token, target.map(|r| Decode.uint(r, "target_id")), probe_inputs, probe.lift())],
					details: [
						{ id: "inputs", label: "Saved inputs table", hidden: items.map(|rs| rs.is_empty()), body: || ProfileView.input_table(items) },
						{ id: "coverage", label: "Function coverage", hidden: functions.map(|rs| rs.is_empty()), body: || ReportTable.named(Called("Function coverage"), [ProfileView.col("name", "Function"), ProfileView.col("module", "Module"), ProfileView.col("line", "Line"), ProfileView.col("edges_hit", "Branches run"), ProfileView.col("edges_total", "Branches")], functions) },
					],
				})
			},
		)
	}

	# ------------------------------------------------------------- the inputs

	Inputs(ctx, st) : {
		token : Signal(ctx, Str),
		items : Signal(ctx, List(Decode.Row)),
		visible : Signal(ctx, List(Decode.Row)),
		selection : Signal(ctx, Decode.Row),
		chosen : Engine.State(ctx, List(Str)),
		picked : Signal(ctx, List(Str)),
		document : Signal(ctx, Decode.Slice),
		input : Engine.Cell(st, Str),
	}

	inputs : ProfileView.Inputs(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	inputs = |p| Html.div(
		"bench-split-main",
		[
			ProfileView.cost_plot(p),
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
										"Selected input: ${ProfileView.input_name(r)}"
									},
								),
							),
						],
					),
					Html.p_s(p.selection.map(ProfileView.input_summary), [Engine.class("check-note")]),
					WitnessView.preview(p.document, p.token, p.selection.map(|r| Decode.text(r, "witness_id"))),
					Engine.when(p.visible.map(|rs| rs.len() > 1), || SliceUi.pick(p.visible.map(|rs| rs.map(|r| r.append(("choice", ProfileView.input_name(r))))), "input_id", "choice", "Saved input", p.input), || Engine.text("")),
				],
			),
		],
	)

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
			picked = p.picked.lift()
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
					ChartFrame.brushed("profile-inputs", "Input cost by size", frame, chosen, |id| [p.input.set(id)]),
					Html.p("Select a point to see its input. Drag across several to profile only those again.", "check-note"),
					Engine.when(
						picked.map(|ids| !ids.is_empty()),
						|| Html.div(
							"toolbar",
							[
								Html.span_s(picked.map(|ids| "${Fmt.plural(ids.len(), "input", "inputs")} chosen"), [Engine.class("muted")]),
								Html.button("Choose all inputs", [], chosen.update(|_| [])),
							],
						),
						|| Engine.text(""),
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

	## A figure that was not recorded is left out.
	input_summary : Decode.Row -> Str
	input_summary = |row| {
		unit = |key, kind, words| Decode.number(row, key).map_ok(|value| "${words}${Fmt.unit(value, kind)}") ?? ""
		instructions = Decode.number(row, "insns_median").map_ok(|value| "${Fmt.compact(value)} instructions") ?? ""
		Str.join_with([unit("byte_len", "bytes", ""), unit("ns_median", "ns", "median "), unit("ns_iqr", "ns", "middle half within "), instructions, unit("alloc_bytes", "bytes", "allocated ")].drop_if(Str.is_empty), " · ")
	}

	input_table : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	input_table = |items| ReportTable.named(
		Called("Saved inputs"),
		[
			ProfileView.col("short", "Input"),
			ProfileView.col("origin_fmt", "Origin"),
			ProfileView.col("bytes_fmt", "Size"),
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
		frame = Chart.layout_ext("profile-inputs", "Input size (bytes)", y_label, scale, Dots, points, selected_id, Err(NoCeiling))
		if frame.marks.is_empty() {
			frame
		} else {
			{ ..frame, keys }
		}
	}

	# --------------------------------------------------- the stacks and source

	stacks : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.State(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	stacks = |document, token, source, focus| {
		keys = document.map(ProfileView.series_keys)
		frames = document.map(|d| Decode.rows(d, "frames").keep_if(|r| Decode.text(r, "kind") == "roc"))
		choices = frames.map(DrawFlame.choices)
		current = { frames, choices, focus: focus.signal() }.Engine.Signal.map(|v| DrawFlame.choice_id(v.frames, v.choices, v.focus))
		Html.div(
			"suite-lenses",
			[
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
								"suite-panel",
								[
									Html.div(
										"bench-section-head",
										[
											Html.h3("Which calls the cost was in", ""),
											Html.select(
												Engine.const("Profile series"),
												displayed,
												offered.map(|xs| Engine.Rows.distinct(xs, |s| s)),
												{ key: |s| s, label: Fmt.metric_label },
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
									DrawFlame.bench_graph(document.lift(), displayed, focus),
								],
							)
						},
					),
				),
				Engine.when(
					document.map(|d| Decode.rows(d, "sources").is_empty()),
					|| Html.p("No source was recorded for this profile.", "muted"),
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
				),
			],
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

	# ----------------------------------------------------------- the overview

	## What the overview says about one profile, from the recording's own
	## summary, or empty when there is none.
	overview_line : Decode.Slice, Str -> Str
	overview_line = |suite, target_id| match Decode.rows(suite, "profile_summary").find_first(|r| Decode.text(r, "target_id") == target_id) {
		Err(_) => ""
		Ok(r) => {
			count = Fmt.plural(Decode.uint(r, "inputs"), "input", "inputs")
			match (Decode.number(r, "ns_min"), Decode.number(r, "ns_max")) {
				(Ok(lo), Ok(hi)) => if lo == hi {
					"${count} · median ${Fmt.unit(lo, "ns")}"
				} else {
					"${count} · input medians ${Fmt.unit(lo, "ns")} to ${Fmt.unit(hi, "ns")}"
				}
				_ => count
			}
		}
	}
}

## The overview counts what was recorded, not the points it was sent.
expect {
	suite = [("profile_points", [[("target_id", "4")]]), ("profile_summary", [[("target_id", "4"), ("inputs", "4096"), ("ns_min", "120"), ("ns_max", "9800")]])]
	ProfileView.overview_line(suite, "4") == "${Fmt.plural(4096, "input", "inputs")} · input medians ${Fmt.unit(120, "ns")} to ${Fmt.unit(9800, "ns")}" and ProfileView.overview_line(suite, "5").is_empty()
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
