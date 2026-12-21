import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import DrawFlame
import Fmt

BenchSource := [].{
	Heat : { cpu : F64, bytes : U64 }
	Pick : { source : Str, path_label : Str, line : U64, name : Str, module_ : Str }
	AllocPeak : { frame_id : Str, name : Str, line : U64, bytes : U64 }
	Selection : { expanded : Bool, jump : U64 }

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token, focus_cell, case_id, series| {
		focus = focus_cell.signal()
		selected = { data, focused: focus, case_id, series }.Engine.Signal.map(|v| BenchSource.selected_frame(v.data, v.focused, v.case_id, v.series))
		source = selected.map(|v| v.source)
		heat = { data, selected, case_id }.Engine.Signal.map(|s| BenchSource.rollup(s.data, s.case_id, s.selected.module_))
		alloc_peak = data.map2(case_id, BenchSource.global_alloc_peak)
		Engine.when(
			selected.map(|v| !v.name.is_empty()),
			|| Html.section(
				"Source code",
				"suite-panel bench-source-panel",
				[
					Engine.element("h2", [], [Engine.text_s(selected.map(|v| "Source code (${v.path_label})"))]),
					Html.p_s(
						selected.map(
							|v| "${Fmt.pretty_fn(v.name)}${
								if v.line > 0 {
									" · line ${v.line.to_str()}"
								} else {
									""
								}
							}",
						),
						[Engine.class("mono muted")],
					),
					Engine.when(
						source.map(|id| !id.is_empty()),
						|| Engine.remount_on(
							source,
							||
								Api.slice(
									token,
									source.map(|id| "/api/source/${id}"),
									|body| {
										file = body.map(|b| Decode.first(b, "source"))
										Html.div(
											"",
											[
												Engine.when(file.map(|r| Decode.text(r, "mtime_mismatch") == "1"), || Html.p("The source differed from the file used to build the executable.", "banner warn"), || Engine.text("")),
												BenchSource.lines(file.map(|r| Decode.text(r, "content").split_on("\n")), selected.lift().map(|v| v.line), heat.lift(), alloc_peak.lift(), focus_cell),
											],
										)
									},
								),
						),
						|| Html.p("No source snapshot is available for this function.", "muted"),
					),
				],
			),
			|| Html.div("suite-panel bench-source-panel", [
				Html.h2("Source code", ""),
				Html.p("Select a function in the call stack or contribution chart to inspect its recorded source.", "muted"),
			]),
		)
	}

	is_platform_path : Str -> Bool
	is_platform_path = |path| path.starts_with("platform/") or path.contains("/platform/") or path.starts_with("stdlib/")

	preferred_sources : Decode.Slice -> Dict(Str, Decode.Row)
	preferred_sources = |data| Decode.rows(data, "sources").fold(
		Dict.empty(),
		|acc, r| {
			mod_ = Decode.text(r, "module")
			path = Decode.text(r, "path")
			if mod_.is_empty() {
				acc
			} else {
				match acc.get(mod_) {
					Err(_) => acc.insert(mod_, r)
					Ok(existing) => {
						if BenchSource.is_platform_path(Decode.text(existing, "path")) and !BenchSource.is_platform_path(path) {
							acc.insert(mod_, r)
						} else {
							acc
						}
					}
				}
			}
		},
	)

	global_alloc_peak : Decode.Slice, Str -> BenchSource.AllocPeak
	global_alloc_peak = |data, case_id| {
		frames = Dict.from_list(Decode.rows(data, "frames").map(|r| (Decode.text(r, "frame_id"), r)))
		Decode.rows(data, "alloc_sites").fold(
			{ frame_id: "", name: "", line: 0.U64, bytes: 0.U64 },
			|best, r| {
				bytes = Decode.uint(r, "requested_bytes")
				if Decode.text(r, "case_id") != case_id or bytes <= best.bytes {
					best
				} else {
					fid = Decode.text(r, "frame_id")
					f = frames.get(fid) ?? r
					{ frame_id: fid, name: Decode.text(f, "name"), line: Decode.uint(f, "line"), bytes }
				}
			},
		)
	}

	selected_frame : Decode.Slice, Str, Str, Str -> BenchSource.Pick
	selected_frame = |data, focused, case_id, series| {
		key = DrawFlame.focus_key(focused)
		frames = Decode.rows(data, "functions").concat(Decode.rows(data, "frames"))
		sources = BenchSource.preferred_sources(data)
		has_src = |r| sources.contains(Decode.text(r, "module"))
		is_app = |r| Decode.text(r, "kind") == "roc" and !BenchSource.is_platform_path(Decode.text(sources.get(Decode.text(r, "module")) ?? [], "path"))
		chosen = if !key.is_empty() {
			frames.find_first(|r| Decode.text(r, "frame_id") == key or DrawFlame.frame_key(r) == key or Decode.text(r, "name") == key) ?? []
		} else if series == "alloc_bytes" {
			sites = Decode.rows(data, "alloc_sites").keep_if(|r| Decode.text(r, "case_id") == case_id and has_src(r))
			top_app_site = sites.keep_if(is_app).sort_with(|a, b| if Decode.uint(b, "requested_bytes") < Decode.uint(a, "requested_bytes") { Before } else if Decode.uint(b, "requested_bytes") > Decode.uint(a, "requested_bytes") { After } else { Same }).first()
			top_any_site = sites.sort_with(|a, b| if Decode.uint(b, "requested_bytes") < Decode.uint(a, "requested_bytes") { Before } else if Decode.uint(b, "requested_bytes") > Decode.uint(a, "requested_bytes") { After } else { Same }).first()
			match top_app_site {
				Ok(r) => r
				Err(_) => match top_any_site {
					Ok(r) => r
					Err(_) => frames.find_first(|r| has_src(r) and is_app(r) and Decode.uint(r, "line") > 0) ?? (frames.find_first(|r| has_src(r) and Decode.uint(r, "line") > 0) ?? [])
				}
			}
		} else {
			fns = Decode.rows(data, "functions").keep_if(|r| Decode.text(r, "series") == series and has_src(r))
			match fns.find_first(is_app) {
				Ok(r) => r
				Err(_) => frames.find_first(|r| has_src(r) and is_app(r) and Decode.uint(r, "line") > 0) ?? (frames.find_first(|r| has_src(r) and Decode.uint(r, "line") > 0) ?? [])
			}
		}
		module_ = Decode.text(chosen, "module")
		src_row = sources.get(module_) ?? []
		path = Decode.text(src_row, "path")
		decl = Decode.uint(chosen, "decl_line")
		{
			source: Decode.text(src_row, "source_id"),
			path_label: if path.is_empty() { module_ } else { path },
			line: if decl > 0 {
				decl
			} else {
				Decode.uint(chosen, "line")
			},
			name: Decode.text(chosen, "name"),
			module_,
		}
	}

	rollup : Decode.Slice, Str, Str -> Dict(U64, BenchSource.Heat)
	rollup = |data, case_id, module_| {
		frames = Dict.from_list(Decode.rows(data, "frames").keep_if(|r| Decode.text(r, "module") == module_).map(|r| (Decode.text(r, "frame_id"), Decode.uint(r, "line"))))
		by_cpu = Decode.rows(data, "function_cases").fold(
			Dict.empty(),
			|map, r| {
				line = frames.get(Decode.text(r, "frame_id")) ?? 0
				if line == 0 or Decode.text(r, "case_id") != case_id or Decode.text(r, "series") != "cpu" {
					map
				} else {
					cpu = Decode.number(r, "share") ?? 0
					entry = map.get(line) ?? blank
					map.insert(line, { ..entry, cpu: entry.cpu + cpu })
				}
			},
		)
		Decode.rows(data, "alloc_sites").fold(
			by_cpu,
			|map, r| {
				line = frames.get(Decode.text(r, "frame_id")) ?? 0
				if line == 0 or Decode.text(r, "case_id") != case_id {
					map
				} else {
					bytes = Decode.uint(r, "requested_bytes")
					entry = map.get(line) ?? blank
					map.insert(line, { ..entry, bytes: entry.bytes + bytes })
				}
			},
		)
	}

	lines : Signal(ctx, List(Str)), Signal(ctx, U64), Signal(ctx, Dict(U64, BenchSource.Heat)), Signal(ctx, BenchSource.AllocPeak), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	lines = |text, declaration, data, alloc_peak, focus_cell| {
		start : BenchSource.Selection
		start = { expanded: False, jump: 0 }
		Engine.state(
			start,
			|pane| {
				hots = data.lift().map(
					|heat| heat.to_list().fold(
						{ cpu: 0.F64, bytes: 0.U64, cpu_at: 0.U64, bytes_at: 0.U64 },
						|best, (line, count)| {
							{
								cpu: best.cpu.max(count.cpu),
								bytes: best.bytes.max(count.bytes),
								cpu_at: if count.cpu > best.cpu {
									line
								} else {
									best.cpu_at
								},
								bytes_at: if count.bytes > best.bytes {
									line
								} else {
									best.bytes_at
								},
							}
						},
					),
				)
				window = { text: text.lift(), line: declaration.lift(), heat: data.lift(), view: pane.signal(), peaks: hots }.Engine.Signal.map(
					|s| {
						anchor = if s.view.jump > 0 {
							s.view.jump
						} else {
							s.line
						}
						first = if anchor < 7 {
							0
						} else {
							anchor - 7
						}
						count = if s.view.expanded {
							100
						} else {
							15
						}
						page = s.text.sublist({ start: first, len: count }).map_with_index(
							|code, i| {
								line = first + i + 1
								value = s.heat.get(line) ?? blank
								{
									line,
									code,
									anchor: line == anchor,
									cpu: if value.cpu > 0 {
										Fmt.share(value.cpu)
									} else {
										""
									},
									bytes: if value.bytes > 0 {
										Fmt.unit(value.bytes.to_f64(), "bytes")
									} else {
										""
									},
									cpu_heat: if s.peaks.cpu > 0 {
										value.cpu / s.peaks.cpu
									} else {
										0
									},
									alloc_heat: if s.peaks.bytes > 0 {
										value.bytes.to_f64() / s.peaks.bytes.to_f64()
									} else {
										0
									},
								}
							},
						)
						{ page, anchor, total: s.text.len(), earlier: first > 0, later: first + count < s.text.len() }
					},
				)
				Html.div(
					"suite-lenses",
					[
						Html.div(
							"toolbar",
							[
								Html.button("Declaration", [], pane.update(|s| { ..s, jump: 0 })),
								Html.action_button(Engine.const("Highest CPU share"), hots.map(|h| h.cpu_at == 0), [], pane.update_by(hots, |s, h| { ..s, jump: h.cpu_at })),
								Html.action_button(
									Engine.const("Most allocated bytes"),
									hots.map(|h| h.bytes_at == 0),
									[],
									pane.update_by(hots, |s, h| { ..s, jump: h.bytes_at }),
								),
								Engine.when(
									hots.map2(alloc_peak.lift(), |h, peak| h.bytes_at == 0 and !peak.frame_id.is_empty()),
									|| Html.action_button(
										alloc_peak.lift().map(|peak| "Jump to ${Fmt.pretty_fn(peak.name)}"),
										Engine.const(False),
										[],
										Engine.handle_by(alloc_peak.lift(), |peak, _| [focus_cell.set(peak.frame_id)]),
									),
									|| Engine.text(""),
								),
								Html.action_button(
									pane.signal().map(
										|s| if s.expanded {
											"Show excerpt"
										} else {
											"Browse file"
										},
									),
									Engine.const(False),
									[],
									pane.update(|s| { ..s, expanded: !s.expanded }),
								),
							],
						),
						Html.p("The gutters show recorded CPU share and allocated bytes at each captured line for the selected case.", "muted"),
						Html.div(
							"suite-source",
							[
								Html.div_attrs(
									[Engine.class("suite-source-row suite-source-head"), Engine.attr("style", "grid-template-columns:4em 6em 9em minmax(max-content,1fr)")],
									[
										Html.span_s(Engine.const("Line"), [Engine.class("suite-line-number")]),
										Html.span_s(Engine.const("CPU %"), []),
										Html.span_s(Engine.const("Allocated"), []),
										Html.span_s(Engine.const("Source"), []),
									],
								),
								Engine.each(
									window.map(|w| Engine.Rows.distinct(w.page, |r| r.line.to_str())),
									|row| {
										Html.div_attrs(
											[
												Engine.class("suite-source-row"),
												Engine.attr_s(
													"style",
													row.field(
														|r| "grid-template-columns:4em 6em 9em minmax(max-content,1fr)${
															if r.anchor {
																";outline:1px solid var(--c0);outline-offset:-1px"
															} else {
																""
															}
														}",
													),
												),
											],
											[
												Html.span_s(row.field(|r| r.line.to_str()), [Engine.class("suite-line-number")]),
												Html.span_s(row.field(|r| r.cpu), [Engine.attr("title", "CPU share"), Engine.attr_s("style", row.field(|r| cpu_heat_style(r.cpu_heat)))]),
												Html.span_s(row.field(|r| r.bytes), [Engine.attr("title", "Allocated bytes"), Engine.attr_s("style", row.field(|r| alloc_heat_style(r.alloc_heat)))]),
												Engine.element("code", [], [Engine.text_s(row.field(|r| r.code))]),
											],
										)
									},
								),
							],
						),
						Engine.when(
							pane.signal().map(|s| s.expanded),
							|| Html.div(
								"toolbar",
								[
									Html.action_button(
										Engine.const("Previous lines"),
										window.map(|w| !w.earlier),
										[],
										pane.update_by(
											window,
											|s, w| {
												..s,
												jump: if w.anchor > 100 {
													w.anchor - 100
												} else {
													1
												},
											},
										),
									),
									Html.action_button(Engine.const("Next lines"), window.map(|w| !w.later), [], pane.update_by(window, |s, w| { ..s, jump: (w.anchor + 100).min(w.total.max(1)) })),
								],
							),
							|| Engine.text(""),
						),
					],
				)
			},
		)
	}
}

blank : BenchSource.Heat
blank = { cpu: 0, bytes: 0 }

cpu_heat_style : F64 -> Str
cpu_heat_style = |value| "background:color-mix(in srgb, var(--warn-bg) ${Fmt.fixed(value.min(1) * 100, 1)}%, transparent)"

alloc_heat_style : F64 -> Str
alloc_heat_style = |value| "background:color-mix(in srgb, var(--c0) ${Fmt.fixed(value.min(1) * 28, 1)}%, transparent)"

expect {
	fixture = [
		("frames", [[("frame_id", "3"), ("line", "14"), ("module", "Array")]]),
		(
			"function_cases",
			[
				[("case_id", "1"), ("frame_id", "3"), ("series", "cpu"), ("share", "0.75")],
				[("case_id", "2"), ("frame_id", "3"), ("series", "cpu"), ("share", "0.5")],
			],
		),
		("alloc_sites", [[("case_id", "1"), ("frame_id", "3"), ("requested_bytes", "128")]]),
	]
	BenchSource.rollup(fixture, "1", "Array").get(14) == Ok({ cpu: 0.75, bytes: 128 })
}

expect {
	src_fixture = [
		("sources", [
			[("source_id", "1"), ("module", "main"), ("path", "examples/queue/main.roc")],
			[("source_id", "2"), ("module", "main"), ("path", "platform/main.roc")],
		]),
		("frames", [
			[("frame_id", "9"), ("name", "fill_and_drain"), ("module", "main"), ("line", "12"), ("kind", "roc")],
		]),
	]
	BenchSource.selected_frame(src_fixture, "", "1", "cpu").path_label == "examples/queue/main.roc"
}
