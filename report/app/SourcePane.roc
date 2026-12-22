import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import DrawFlame
import Fmt
import Scan
import SliceUi

## A recorded source file with what each line cost beside it. Every page that
## shows source uses this one.
SourcePane := [].{

	## A cost column. `label` says self or inclusive; `help` says what that
	## means for this column.
	Column : { key : Str, label : Str, help : Str, color : Str }

	## One cell: its text, how strong its tint is from 0 to 1, and whether it
	## is a line that never ran.
	Cell : { text : Str, heat : F64, missed : Bool }

	Jump : { label : Str, line : U64 }

	## `columns` and `cells` are keyed alike, so a line may leave a cell out.
	## `open_at` is the line shown first and 0 opens the top of the file.
	Gutter : { columns : List(SourcePane.Column), cells : Dict((U64, Str), SourcePane.Cell), jumps : List(SourcePane.Jump), open_at : U64, note : Str }

	empty : SourcePane.Gutter
	empty = { columns: [], cells: Dict.empty(), jumps: [], open_at: 0, note: "" }

	# ------------------------------------------------------------ attribution

	Heat : { own : F64, within : F64 }
	Attributed : { lines : Dict(U64, SourcePane.Heat), total : F64 }

	is_platform_path : Str -> Bool
	is_platform_path = |path| path.starts_with("platform/") or path.contains("/platform/") or path.starts_with("stdlib/")

	## The kind of frame that a file's code runs in.
	frame_kind : Str -> Str
	frame_kind = |path| if path.starts_with("stdlib/") {
		"builtin"
	} else if SourcePane.is_platform_path(path) {
		"platform"
	} else {
		"roc"
	}

	## Spread one series of recorded stacks over the lines of one module.
	##
	## `within` counts each stack once for every line it passes through, however
	## often the line recurs. `own` gives the whole stack to one line: the
	## deepest frame of the same kind of code, so what a line asks a builtin to
	## do is charged to the line. Neither can pass `total`.
	attribute : SourcePane.Paths, Str, Str -> SourcePane.Attributed
	attribute = |paths, module_, kind| {
		paths.fold(
			{ lines: Dict.empty(), total: 0.F64 },
			|out, { path: whole, weight }| {
				if weight <= 0 {
					out
				} else {
					path = whole.keep_if(|f| f.kind == kind).map(|f| { mine: f.module_ == module_, line: f.line })
					passed = Set.from_list(path.keep_if(|f| f.mine and f.line > 0).map(|f| f.line)).to_list()
					with_within = passed.fold(
						out.lines,
						|lines, line| {
							held = lines.get(line) ?? { own: 0, within: 0 }
							lines.insert(line, { ..held, within: held.within + weight })
						},
					)
					lines = match path.last() {
						Ok(f) if f.mine and f.line > 0 => {
							held = with_within.get(f.line) ?? { own: 0, within: 0 }
							with_within.insert(f.line, { ..held, own: held.own + weight })
						}
						_ => with_within
					}
					{ lines, total: out.total + weight }
				}
			},
		)
	}

	hottest : Dict(U64, SourcePane.Heat), (SourcePane.Heat -> F64) -> U64
	hottest = |lines, value| lines.to_list().fold(
		{ line: 0.U64, most: 0.F64 },
		|best, (line, heat)| {
			v = value(heat)
			if v > best.most or (v == best.most and v > 0 and line < best.line) {
				{ line, most: v }
			} else {
				best
			}
		},
	).line

	most : Dict(U64, SourcePane.Heat), (SourcePane.Heat -> F64) -> F64
	most = |lines, value| lines.to_list().fold(0.F64, |m, (_, heat)| m.max(value(heat)))

	share_text : F64, F64 -> Str
	share_text = |part, whole| if part <= 0 or whole <= 0 {
		""
	} else if part / whole < 0.0005 {
		"<0.1%"
	} else {
		Fmt.share(part / whole)
	}

	## The columns for the stacks and coverage that were recorded. A series
	## that was not recorded has no column, rather than one of zeros.
	gutter : { cpu : SourcePane.Attributed, bytes : SourcePane.Attributed, coverage : List({ line : U64, hits : U64 }) } -> SourcePane.Gutter
	gutter = |r| {
		own = |heat| heat.own
		within = |heat| heat.within
		has_cpu = r.cpu.total > 0
		has_bytes = r.bytes.total > 0
		has_hits = !r.coverage.is_empty()
		# Some recordings only know that a line ran, not how often.
		counted = r.coverage.any(|c| c.hits > 0)
		# A counter can be on another line than the code it counts, so a line
		# with a cost of its own did run whatever its counter says.
		costly = |line| r.cpu.lines.contains(line) or r.bytes.lines.contains(line)
		idle = |c| c.hits == 0 and !costly(c.line)
		column = |shown, key, label, help, color| if shown {
			[{ key, label, help, color }]
		} else {
			[]
		}
		put = |cells, attributed, key, value, text| {
			peak = SourcePane.most(attributed.lines, value)
			attributed.lines.to_list().fold(
				cells,
				|held, (line, heat)| {
					v = value(heat)
					if v <= 0 {
						held
					} else {
						held.insert(
							(line, key),
							{
								text: text(v),
								heat: if peak > 0 {
									v / peak
								} else {
									0
								},
								missed: False,
							},
						)
					}
				},
			)
		}
		with_hits = r.coverage.fold(
			Dict.empty(),
			|held, c| held.insert(
				(c.line, "hits"),
				{
					text: if c.hits > 0 {
						"${Fmt.compact(c.hits.to_f64())}×"
					} else if costly(c.line) {
						if (counted) "ran" else "yes"
					} else if counted {
						"0"
					} else {
						"no"
					},
					heat: 0,
					missed: idle(c),
				},
			),
		)
		with_own = put(with_hits, r.cpu, "cpu", own, |v| SourcePane.share_text(v, r.cpu.total))
		with_within = put(with_own, r.cpu, "within", within, |v| SourcePane.share_text(v, r.cpu.total))
		cells = put(with_within, r.bytes, "bytes", own, |v| Fmt.unit(v, "bytes"))
		hot = SourcePane.hottest(r.cpu.lines, own)
		wide = SourcePane.hottest(r.cpu.lines, within)
		heavy = SourcePane.hottest(r.bytes.lines, own)
		missed = r.coverage.fold(
			0.U64,
			|first, c| if idle(c) and (first == 0 or c.line < first) {
				c.line
			} else {
				first
			},
		)
		covered = r.coverage.count_if(|c| !idle(c))
		{
			columns: column(
				has_hits,
				"hits",
				if (counted) "Times run" else "Ran",
				if counted {
					"How often the line ran in the coverage pass. \"ran\" means it had a cost but no count of its own"
				} else {
					"Whether the line had a cost. How often it ran was not recorded"
				},
				"",
			)
				.concat(column(has_cpu, "cpu", "CPU self", "Share of CPU samples taken on this line, with the builtins and host code it called", "var(--warnc)"))
				.concat(column(has_cpu, "within", "CPU inclusive", "Share of CPU samples on this line or in anything it called", "var(--warnc)"))
				.concat(column(has_bytes, "bytes", "Allocated self", "Bytes this line asked for, with the builtins it called", "var(--c0)")),
			cells,
			jumps: [
				{
					label: "Most CPU",
					line: if hot > 0 {
						hot
					} else {
						wide
					},
				},
				{ label: "Most allocated", line: heavy },
				{ label: "First line never run", line: missed },
			].keep_if(|j| j.line > 0),
			open_at: [hot, wide, heavy, missed].find_first(|line| line > 0) ?? (r.coverage.first().map_ok(|c| c.line) ?? 0),
			note: Str.join_with(
				[
					if has_hits {
						"${covered.to_str()} of ${Fmt.plural(r.coverage.len(), "measured line", "measured lines")} ran"
					} else {
						""
					},
					if has_cpu and r.cpu.lines.is_empty() {
						"No CPU sample was in this file"
					} else {
						""
					},
					if has_bytes and r.bytes.lines.is_empty() {
						"No allocation came from this file"
					} else {
						""
					},
					if !has_cpu and !has_bytes and !has_hits {
						"No cost was recorded for the lines of this file"
					} else {
						""
					},
				].drop_if(Str.is_empty),
				". ",
			),
		}
	}

	## Why the file shown is not the file that was built, or empty when it is.
	## Recordings made before reasons were kept only have the flag.
	mismatch : Decode.Row -> Str
	mismatch = |file| {
		reason = Decode.text(file, "mismatch_reason")
		if reason.is_empty() and Decode.text(file, "mtime_mismatch") != "1" {
			""
		} else {
			"This file changed since the build${
				if reason.is_empty() {
					""
				} else {
					" (${reason})"
				}
			}. The costs below may be beside the wrong lines. Build and record again to line them up."
		}
	}

	## Why a profile or a benchmark has no source, and what to do about it.
	## Only a build without debug info is told to use `--debug`.
	no_source : Decode.Slice -> Str
	no_source = |data| {
		no_debug = Decode.text(Decode.first(data, "run_meta"), "debug_info") == "0" or Decode.rows(data, "notes").any(|n| Decode.text(n, "message").starts_with("no debug info"))
		missing = Decode.rows(data, "frames").fold(
			[],
			|names, r| {
				name = Decode.text(r, "module")
				if Decode.text(r, "kind") != "roc" or Decode.uint(r, "line") == 0 or name.is_empty() or names.contains(name) {
					names
				} else {
					names.append(name)
				}
			},
		)
		if no_debug {
			"No source is shown, because the program was built without debug info. Build it again with roc build --debug, then record again. The measurements here are valid without it."
		} else if missing.is_empty() {
			"No source is shown, because no recorded sample or allocation has a line of Roc source."
		} else {
			"No source is shown, because the source of ${Str.join_with(missing, ", ")} was not found when this was recorded. Record again with --source-dir=DIR, where DIR is the directory that holds it."
		}
	}

	expect {
		frame = |module_, line, kind| [("module", module_), ("line", line), ("kind", kind)]
		says = |doc, words| SourcePane.no_source(doc).contains(words)
		known = [("frames", [frame("Queue", "2", "roc"), frame("Queue", "9", "roc"), frame("List", "3", "builtin")])]
		off = [("run_meta", [[("debug_info", "0")]]), ("frames", [frame("Queue", "0", "roc")])]
		noted = [("notes", [[("message", "no debug info: rebuild with --debug for Roc function names and lines")]])]
		says(off, "roc build --debug") and says(noted, "roc build --debug") and says(known, "the source of Queue was not found")
			and !says(known, "--debug") and says([], "no recorded sample") and !says([], "--debug")
	}

	# -------------------------------------------------- which file is shown

	## Recorded stacks: a document with its frames, and the series to read.
	Series : { doc : Decode.Slice, name : Str }

	## The stacks of one series once read, outermost frame first.
	Paths : List({ path : List({ module_ : Str, kind : Str, line : U64 }), weight : F64 })

	read : SourcePane.Series -> SourcePane.Paths
	read = |{ doc, name }| {
		frames = Dict.from_list(Decode.rows(doc, "frames").map(|r| (Decode.uint(r, "frame_id"), { module_: Decode.text(r, "module"), kind: Decode.text(r, "kind"), line: Decode.uint(r, "line") })))
		stacks = Dict.from_list(Decode.rows(doc, "stacks").map(|r| (Decode.text(r, "stack_id"), Decode.text(r, "frame_ids_json"))))
		Decode.rows(doc, "weights").keep_if(
			|r| {
				key = Decode.text(r, "series")
				key.is_empty() or key == name
			},
		).map(
			|r| {
				ids = (Scan.uints((stacks.get(Decode.text(r, "stack_id")) ?? "").to_utf8(), 0).map_ok(|found| found.value)) ?? []
				{ path: ids.keep_oks(|id| frames.get(id)), weight: Decode.number(r, "weight") ?? 0 }
			},
		)
	}

	## The files, the app's own first and the costliest first among them.
	ordered : List(Decode.Row), SourcePane.Paths -> List(Decode.Row)
	ordered = |sources, cpu| {
		cost = cpu.fold(
			Dict.empty(),
			|held, { path, weight }| match path.keep_if(|f| f.kind == "roc").last() {
				Ok(f) => held.insert(f.module_, (held.get(f.module_) ?? 0) + weight)
				Err(_) => held
			},
		)
		rank = |r| if SourcePane.is_platform_path(Decode.text(r, "path")) {
			-1.F64
		} else {
			cost.get(Decode.text(r, "module")) ?? 0
		}
		sources.map(|r| { r, rank: rank(r) }).sort_with(
			|a, b| if a.rank > b.rank {
				Before
			} else if a.rank < b.rank {
				After
			} else {
				Same
			},
		).map(|e| e.r)
	}

	Shown : { id : Str, module_ : Str, kind : Str, line : U64, subject : Str }

	## The file and line to open. A file the reader picked wins, then the
	## selected function's, then the first. A function whose file was not
	## recorded has none, rather than somebody else's.
	resolve : Decode.Slice, List(Decode.Row), Str, Str -> SourcePane.Shown
	resolve = |data, files, focused, picked| {
		frame = DrawFlame.frame_of(Decode.rows(data, "functions").keep_if(|r| !Decode.text(r, "name").is_empty()).concat(Decode.rows(data, "frames")), focused)
		declared = Decode.uint(frame, "decl_line")
		line = if declared > 0 {
			declared
		} else {
			Decode.uint(frame, "line")
		}
		module_ = Decode.text(frame, "module")
		kind = Decode.text(frame, "kind")
		own = files.find_first(|r| !module_.is_empty() and Decode.text(r, "module") == module_ and (kind.is_empty() or SourcePane.frame_kind(Decode.text(r, "path")) == kind)) ?? []
		row = match files.find_first(|r| Decode.text(r, "source_id") == picked) {
			Ok(r) if !picked.is_empty() => r
			_ => if frame.is_empty() {
				files.first() ?? []
			} else {
				own
			}
		}
		here = !own.is_empty() and Decode.text(own, "source_id") == Decode.text(row, "source_id")
		{
			id: Decode.text(row, "source_id"),
			module_: Decode.text(row, "module"),
			kind: SourcePane.frame_kind(Decode.text(row, "path")),
			line: if here {
				line
			} else {
				0
			},
			subject: if frame.is_empty() or (!here and !row.is_empty()) {
				""
			} else {
				"${Fmt.pretty_fn(Decode.text(frame, "name"))}${
					if line > 0 {
						", line ${line.to_str()}"
					} else {
						""
					}
				}"
			},
		}
	}

	## A picker over the recorded files and the chosen one with its costs.
	browse : {
		uid : Str,
		token : Signal(ctx, Str),
		data : Signal(ctx, Decode.Slice),

		## `lead` says which cost orders the files and picks the first line.
		stacks : Signal(ctx, { cpu : SourcePane.Series, bytes : SourcePane.Series, lead : [Cpu, Memory] }),
		focus : Signal(ctx, Str),
		picked : Engine.State(ctx, Str),
	} -> Elem(ctx)
	browse = |p| Engine.derive(
		# Both the order of the files and the cost of each line come from the
		# stacks, so those are read once here.
		p.data.map2(
			p.stacks,
			|d, s| {
				cpu = SourcePane.read(s.cpu)
				bytes = SourcePane.read(s.bytes)
				{ files: SourcePane.ordered(Decode.rows(d, "sources"), if (s.lead == Memory) bytes else cpu), cpu, bytes, lead: s.lead }
			},
		),
		|stacks_| {
			picked = p.picked.lift()
			files = stacks_.map(|r| r.files)
			Engine.derive(
				{ data: p.data.lift(), files, focus: p.focus.lift(), picked: picked.signal() }.Engine.Signal.map(|v| SourcePane.resolve(v.data, v.files, v.focus, v.picked)),
				|shown| Engine.derive(
					{ shown, stacks: stacks_.lift(), data: p.data.lift().lift() }.Engine.Signal.map(
						|v| {
							costs = SourcePane.gutter({
								cpu: SourcePane.attribute(v.stacks.cpu, v.shown.module_, v.shown.kind),
								bytes: SourcePane.attribute(v.stacks.bytes, v.shown.module_, v.shown.kind),
								coverage: Decode.rows(v.data, "lines").keep_if(|r| Decode.text(r, "source_id") == v.shown.id).map(|r| { line: Decode.uint(r, "line"), hits: Decode.uint(r, "hits") }),
							})
							heaviest = costs.jumps.find_first(|jump| jump.label == "Most allocated")
							match heaviest {
								Ok(jump) if v.stacks.lead == Memory => { ..costs, open_at: jump.line }
								_ => costs
							}
						},
					),
					|costs| {
						place = shown.lift()
						choice = picked.lift().lift()
						Html.div(
							"suite-lenses",
							[
								Engine.watch_changes(p.focus.lift().lift().lift(), |_| [Engine.again({})], choice.on_result(|_, _, _| "")),
								Html.div(
									"toolbar",
									[
										Html.span_s(Engine.const("Source file"), [Engine.class("muted")]),
										Html.select(
											Engine.const("Source file"),
											files.lift().lift().map2(place, |rows, s| rows.find_first(|r| Decode.text(r, "source_id") == s.id) ?? []),
											files.lift().lift().map2(
												place,
												|rows, s| Engine.Rows.distinct(
													if s.id.is_empty() {
														[[]].concat(rows)
													} else {
														rows
													},
													|r| Decode.text(r, "source_id"),
												),
											),
											{
												key: |r| Decode.text(r, "source_id"),
												label: |r| if r.is_empty() {
													"Not recorded"
												} else {
													Decode.text(r, "path")
												},
											},
											[],
											choice.set_value(
												|held, event| match event {
													Chose(r) => Decode.text(r, "source_id")
													NotOffered => held
												},
											),
										),
									],
								),
								SourcePane.view({ uid: p.uid, data: p.data.lift().lift().lift(), token: p.token.lift().lift().lift(), source: place.map(|s| s.id), gutter: costs, focus: place.map(|s| s.line), subject: place.map(|s| s.subject) }),
							],
						)
					},
				),
			)
		},
	)

	# ------------------------------------------------------------ the element

	page = 100.U64

	## `Follow` shows the focused line, else the most useful one.
	Place : { at : [Follow, Line(U64), From(U64)], jumps : U64 }

	Window : { first : U64, anchor : U64 }

	window : SourcePane.Place, U64, U64, U64 -> SourcePane.Window
	window = |place, focus, open_at, count| {
		around = |line| {
			first: if line > 7 {
				(line - 7).min(count.max(1) - 1)
			} else {
				0
			},
			anchor: line,
		}
		home = if focus > 0 {
			focus
		} else {
			open_at
		}
		match place.at {
			Follow => around(home)
			Line(n) => around(n)
			From(n) => { first: n.min(count.max(1) - 1), anchor: 0 }
		}
	}

	## The text of a file that came with the target, or nothing.
	sent : Decode.Slice, Str -> Decode.Row
	sent = |data, id| Decode.rows(data, "source_texts").find_first(|r| Decode.text(r, "source_id") == id) ?? []

	## The file with id `source`, read when it is shown. `focus` is a line to
	## open at, or 0. `subject` says what is shown, such as a function's name.
	view : { uid : Str, data : Signal(ctx, Decode.Slice), token : Signal(ctx, Str), source : Signal(ctx, Str), gutter : Signal(ctx, SourcePane.Gutter), focus : Signal(ctx, U64), subject : Signal(ctx, Str) } -> Elem(ctx)
	view = |props| Engine.when(
		props.source.map(|id| !id.is_empty()),
		|| Engine.remount_on(
			props.source,
			|| {
				held = props.data.map2(props.source, SourcePane.sent)
				Engine.when(
					held.map(|file| !file.is_empty()),
					|| SourcePane.pane(props.uid, held, props.gutter, props.focus, props.subject),
					|| Api.slice(
						props.token,
						props.source.map(|id| "/api/source/${id}"),
						|body| {
							file = body.map(|b| Decode.first(b, "source"))
							SourcePane.pane(props.uid, file, props.gutter.lift(), props.focus.lift(), props.subject.lift())
						},
					),
				)
			},
		),
		|| Html.p("No source was recorded for this function.", "muted"),
	)

	pane : Str, Signal(ctx, Decode.Row), Signal(ctx, SourcePane.Gutter), Signal(ctx, U64), Signal(ctx, Str) -> Elem(ctx)
	pane = |uid, file, gutter_, focus_, subject| {
		start : SourcePane.Place
		start = { at: Follow, jumps: 0 }
		Engine.state(
			start,
			|place| {
				text = file.lift().map(|r| Decode.text(r, "content").split_on("\n"))
				costs = gutter_.lift()
				focus = focus_.lift()
				count = text.map(|lines| lines.len())
				shown = { place: place.signal(), focus, costs, count }.Engine.Signal.map(|s| SourcePane.window(s.place, s.focus, s.costs.open_at, s.count))
				rows = text.map2(shown, |lines, w| lines.sublist({ start: w.first, len: SourcePane.page }).map_with_index(|code, i| { line: w.first + i + 1, code, anchor: w.first + i + 1 == w.anchor }))
				wrong = file.lift().map(SourcePane.mismatch)
				jumps = { costs, focus, count }.Engine.Signal.map(
					|{ costs: g, focus: line, count: lines }| (
						if line > 0 {
							[{ label: "Function", line }]
						} else {
							[]
						}
					).concat(g.jumps).keep_if(|j| j.line <= lines),
				)
				later = shown.map2(count, |w, n| w.first + SourcePane.page < n)
				line_ref = |line| "${uid}-line-${line.to_str()}"
				Html.div(
					"source-pane",
					[
						Html.div(
							"source-head",
							[
								Engine.element("h3", [Engine.class("mono")], [Engine.text_s(file.lift().map(|r| Decode.text(r, "path")))]),
								Html.p_s(subject.lift(), [Engine.class("muted mono")]),
							],
						),
						Engine.when(wrong.map(|why| !why.is_empty()), || Html.p_s(wrong, [Engine.class("banner warn"), Engine.test_id("${uid}-mismatch")]), || Engine.text("")),
						Engine.when(costs.map(|g| !g.note.is_empty()), || Html.p_s(costs.map(|g| "${g.note}."), [Engine.class("muted")]), || Engine.text("")),
						# A jump scrolls to its line. Opening the page or picking another
						# function only moves the lines inside the pane.
						Engine.watch_changes(
							place.signal().map(
								|p| {
									count: p.jumps,
									line: match p.at {
										Line(n) => n
										_ => 0
									},
								},
							),
							|jump| if jump.line == 0 {
								[]
							} else {
								[Engine.command(Engine.scroll_into_view(line_ref(jump.line), { block: Nearest }))]
							},
							Engine.ignore({}),
						),
						# Choosing another function takes the pane there, whatever was jumped to.
						Engine.watch_changes(focus, |_| [Engine.again({})], place.on_result(|p, _, _| { ..p, at: Follow })),
						Html.div(
							"toolbar",
							[
								Engine.each(
									jumps.map(|js| Engine.Rows.distinct(js, |j| j.label)),
									|jump| Html.action_button(
										jump.field(|j| "${j.label}: line ${j.line.to_str()}"),
										Engine.const(False),
										[],
										place.lift_row().set_value_by(jump.field(|j| j.line), |p, line, _| { at: Line(line), jumps: p.jumps + 1 }),
									),
								),
							],
						),
						Html.div_attrs(
							[Engine.class("source-scroll"), Engine.attr("tabindex", "0"), Engine.attr("role", "region"), Engine.attr("aria-label", "Source code and costs by line")],
							[
								# A new part of the file starts at its top, not where the last
								# part was scrolled to.
								Engine.remount_on(
									shown.map(|w| w.first),
									|| Engine.element(
										"table",
										[Engine.class("source-table")],
										[
											Engine.element(
												"thead",
												[],
												[
													Engine.element(
														"tr",
														[],
														[
															Engine.element("th", [Engine.attr("scope", "col"), Engine.class("num")], [Engine.text("Line")]),
															Engine.each(costs.map(|g| Engine.Rows.distinct(g.columns, |c| c.key)), |c| Engine.element("th", [Engine.attr("scope", "col"), Engine.class("num"), Engine.attr_s("title", c.field(|x| x.help))], [Engine.text_s(c.field(|x| x.label))])),
															Engine.element("th", [Engine.attr("scope", "col")], [Engine.text("Source")]),
														],
													),
												],
											),
											Engine.element(
												"tbody",
												[],
												[
													Engine.each(
														rows.map(|rs| Engine.Rows.distinct(rs, |r| r.line.to_str())),
														|row| Engine.element(
															"tr",
															[
																Engine.ref_s(row.field(|r| line_ref(r.line))),
																Engine.class_s(
																	row.field(
																		|r| if r.anchor {
																			"at"
																		} else {
																			""
																		},
																	),
																),
															],
															[
																Engine.element("td", [Engine.class("num line")], [Engine.text_s(row.field(|r| r.line.to_str()))]),
																Engine.each(
																	costs.lift_row().map(|g| Engine.Rows.distinct(g.columns, |c| c.key)),
																	|c| {
																		cell = { costs: costs.lift_row().lift_row(), line: row.field(|r| r.line).lift_row(), column: c.item() }.Engine.Signal.map(
																			|v| {
																				held = v.costs.cells.get((v.line, v.column.key)) ?? { text: "", heat: 0, missed: False }
																				{ held, color: v.column.color }
																			},
																		)
																		Engine.element(
																			"td",
																			[
																				Engine.class_s(
																					cell.map(
																						|v| if v.held.missed {
																							"num missed"
																						} else {
																							"num"
																						},
																					),
																				),
																				Engine.attr_s(
																					"style",
																					cell.map(
																						|v| if v.held.heat <= 0 {
																							""
																						} else {
																							"background:color-mix(in srgb, ${v.color} ${Fmt.fixed(6 + v.held.heat.min(1) * 30, 0)}%, transparent)"
																						},
																					),
																				),
																			],
																			[Engine.text_s(cell.map(|v| v.held.text))],
																		)
																	},
																),
																Engine.element("td", [Engine.class("code")], [Engine.element("code", [], [Engine.text_s(row.field(|r| r.code))])]),
															],
														),
													),
												],
											),
										],
									),
								),
							],
						),
						Engine.when(
							count.map(|n| n > SourcePane.page),
							|| Html.div(
								"toolbar",
								[
									Html.action_button(
										Engine.const("Earlier lines"),
										shown.map(|w| w.first == 0),
										[],
										place.set_value_by(
											shown,
											|p, w, _| {
												..p,
												at: From(
													if w.first > SourcePane.page {
														w.first - SourcePane.page
													} else {
														0
													},
												),
											},
										),
									),
									Html.p_s(shown.map2(count, |w, n| "Lines ${(w.first + 1).to_str()} to ${(w.first + SourcePane.page).min(n).to_str()} of ${n.to_str()}"), [Engine.class("muted")]),
									Html.action_button(Engine.const("Later lines"), later.map(|more| !more), [], place.set_value_by(shown, |p, w, _| { ..p, at: From(w.first + SourcePane.page) })),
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

## A stack that passes through line 8 twice, a builtin called from line 12,
## and one that never enters the file.
stacks : Decode.Slice
stacks = [
	(
		"frames",
		[
			[("frame_id", "1"), ("module", "main"), ("kind", "roc"), ("line", "8")],
			[("frame_id", "2"), ("module", "main"), ("kind", "roc"), ("line", "12")],
			[("frame_id", "3"), ("module", "List"), ("kind", "builtin"), ("line", "40")],
			[("frame_id", "4"), ("module", "main"), ("kind", "platform"), ("line", "8")],
		],
	),
	(
		"stacks",
		[
			[("stack_id", "1"), ("frame_ids_json", "[4,1,1,2,3]")],
			[("stack_id", "2"), ("frame_ids_json", "[4,1]")],
			[("stack_id", "3"), ("frame_ids_json", "[4]")],
		],
	),
	(
		"weights",
		[
			[("series", "cpu"), ("stack_id", "1"), ("weight", "60")],
			[("series", "cpu"), ("stack_id", "2"), ("weight", "20")],
			[("series", "cpu"), ("stack_id", "3"), ("weight", "20")],
			[("series", "alloc_bytes"), ("stack_id", "1"), ("weight", "4096")],
		],
	),
]

## A line on a stack twice counts once, so no share passes 100%, and the
## platform's own `main` is not the app's.
expect {
	r = SourcePane.attribute(SourcePane.read({ doc: stacks, name: "cpu" }), "main", "roc")
	r.total == 100 and r.lines.get(8) == Ok({ own: 20, within: 80 }) and r.lines.get(12) == Ok({ own: 60, within: 60 })
}

## Memory a builtin asked for shows on the app line that called it.
expect {
	g = SourcePane.gutter({ cpu: { lines: Dict.empty(), total: 0 }, bytes: SourcePane.attribute(SourcePane.read({ doc: stacks, name: "alloc_bytes" }), "main", "roc"), coverage: [] })
	g.cells.get((12, "bytes")).map_ok(|c| c.text) == Ok("4.0 KiB") and g.columns.map(|c| c.label) == ["Allocated self"] and g.open_at == 12
}

## Series that were not recorded have no column, and the pane says so.
expect {
	none = { lines: Dict.empty(), total: 0 }
	g = SourcePane.gutter({ cpu: none, bytes: none, coverage: [] })
	g.columns.is_empty() and g.note.starts_with("No cost was recorded")
}

expect SourcePane.mismatch([("mtime_mismatch", "0")]) == ""
expect SourcePane.mismatch([("mtime_mismatch", "1")]).starts_with("This file changed since the build.")
expect SourcePane.mismatch([("mtime_mismatch", "1"), ("mismatch_reason", "newer than the build")]).starts_with("This file changed since the build (newer than the build).")

## A jump puts its line near the top of the window.
expect SourcePane.window({ at: Follow, jumps: 0 }, 0, 243, 400) == { first: 236, anchor: 243 }
expect SourcePane.window({ at: Line(9), jumps: 1 }, 50, 243, 400) == { first: 2, anchor: 9 }
expect SourcePane.window({ at: Follow, jumps: 0 }, 0, 0, 3) == { first: 0, anchor: 0 }

## An app file wins over a platform file of the same module name, the
## costliest file opens first, and a function without a recorded file shows
## none. The dashboard once showed another program's `main` here.
expect {
	data = [
		(
			"sources",
			[
				[("source_id", "1"), ("module", "main"), ("path", "platform/main.roc")],
				[("source_id", "2"), ("module", "Idle"), ("path", "app/Idle.roc")],
				[("source_id", "3"), ("module", "main"), ("path", "app/main.roc")],
			],
		),
		(
			"frames",
			[
				[("frame_id", "1"), ("module", "main"), ("kind", "roc"), ("line", "8"), ("name", "go")],
				[("frame_id", "5"), ("module", "Gone"), ("kind", "roc"), ("line", "3"), ("name", "lost")],
			],
		),
	]
	files = SourcePane.ordered(Decode.rows(data, "sources"), SourcePane.read({ doc: stacks, name: "cpu" }))
	none = SourcePane.resolve(data, files, "", "")
	go = SourcePane.resolve(data, files, "1", "")
	lost = SourcePane.resolve(data, files, "5", "")
	other = SourcePane.resolve(data, files, "1", "2")
	files.map(|r| Decode.text(r, "source_id")) == ["3", "2", "1"] and none.id == "3" and go.id == "3" and go.line == 8 and lost.id.is_empty() and lost.subject == "lost, line 3" and other.id == "2" and other.line == 0
}

## A line with samples is never reported as one that never ran.
expect {
	g = SourcePane.gutter({ cpu: SourcePane.attribute(SourcePane.read({ doc: stacks, name: "cpu" }), "main", "roc"), bytes: { lines: Dict.empty(), total: 0 }, coverage: [{ line: 12, hits: 0 }, { line: 30, hits: 0 }] })
	g.cells.get((12, "hits")).map_ok(|c| (c.text, c.missed)) == Ok(("yes", False)) and g.columns.first().map_ok(|c| c.label) == Ok("Ran") and g.jumps.last().map_ok(|j| j.line) == Ok(30) and g.note.starts_with("1 of 2")
}
