import pf.Engine exposing [Elem, Signal]
import pf.Html
import Decode
import Outcome

## The one table. Words wrap between words, codes and numbers stay on one
## line, a column of numbers lines up on the right, and a table that is wider
## than the page scrolls inside its own box.
ReportTable := [].{
	Column : { key : Str, label : Str, gap : ReportTable.Gap }

	column : Str, Str -> ReportTable.Column
	column = |key, label| { key, label, gap: Say }

	## A column whose empty cells mean that there is nothing to say.
	quiet : Str, Str -> ReportTable.Column
	quiet = |key, label| { key, label, gap: Quiet }

	Cell : { text : Str, placeholder : Bool, href : Str }

	## `Words` wraps, `Code` is monospaced, `Number` lines up on the right and
	## `Result` is a recorded outcome with its tone.
	Look : [Words, Code, Number, Result]
	Field : { label : Str, look : ReportTable.Look, gap : ReportTable.Gap, read : Decode.Row -> Outcome.Words }

	words : Str, (Decode.Row -> Str) -> ReportTable.Field
	words = |label, read| { label, look: Words, gap: Say, read: |r| { text: read(r), tone: Neutral } }

	code : Str, (Decode.Row -> Str) -> ReportTable.Field
	code = |label, read| { label, look: Code, gap: Say, read: |r| { text: read(r), tone: Neutral } }

	number : Str, (Decode.Row -> Str) -> ReportTable.Field
	number = |label, read| { label, look: Number, gap: Say, read: |r| { text: read(r), tone: Neutral } }

	result : Str, (Decode.Row -> Outcome.Words) -> ReportTable.Field
	result = |label, read| { label, look: Result, gap: Say, read }

	## `Titled` shows a heading, for a section that holds several blocks.
	## `Called` only names the table for a screen reader, where the text above
	## it says what it is.
	Title : [Titled(Str), Called(Str)]

	## A column that is empty in every row is left out. `Say` names it below
	## the table, because the reader expects a value there. `Quiet` does not,
	## because an empty cell means there is nothing to say.
	Gap : [Say, Quiet]

	quietly : ReportTable.Field -> ReportTable.Field
	quietly = |field| { ..field, gap: Quiet }

	remarks : Str, (Decode.Row -> Str) -> ReportTable.Field
	remarks = |label, read| ReportTable.quietly(ReportTable.words(label, read))

	typed : ReportTable.Title, List(ReportTable.Field), Signal(ctx, List(Decode.Row)), Str -> Elem(ctx)
	typed = |title, fields, items, empty| {
		(name, heading) = match title {
			Titled(text) => (text, Html.h3(text, ""))
			Called(text) => (text, Engine.text(""))
		}
		drawn = items.map(|rs| ReportTable.drawn_columns(fields, rs))
		Html.section(
			name,
			"suite-table-section",
			[
				heading,
				ReportTable.grid(
					drawn.map(
						|d| d.fields.map(
							|f| {
								label: f.label,
								class: if f.look == Number {
									"num"
								} else {
									""
								},
							},
						),
					),
					drawn.map(
						|d| d.rows.map(
							|cells| cells.map(
								|cell| {
									blank = cell.words.text.is_empty()
									tone = if cell.look == Result and !blank {
										" suite-result ${Outcome.tone_class(cell.words.tone)}"
									} else {
										""
									}
									{
										text: if blank {
											"—"
										} else {
											cell.words.text
										},
										class: "${ReportTable.look_class(cell.look)}${tone}",
										href: "",
									}
								},
							),
						),
					),
					empty,
					|cell| cell,
				),
				Html.p_s(drawn.map(|d| ReportTable.gap_note(d.gaps)), [Engine.class("check-note")]),
			],
		)
	}

	Filled : { fields : List({ label : Str, look : ReportTable.Look }), rows : List(List({ look : ReportTable.Look, words : Outcome.Words })), gaps : List(Str) }

	drawn_columns : List(ReportTable.Field), List(Decode.Row) -> ReportTable.Filled
	drawn_columns = |fields, rows| {
		cells = rows.map(|r| fields.map(|f| { look: f.look, words: (f.read)(r) }))
		empty_at = |i| !rows.is_empty() and cells.all(|r| r.get(i).map_ok(|c| ["", "—"].contains(c.words.text)) ?? True)
		empties = fields.map_with_index(|_, i| empty_at(i))
		keep = |xs| xs.map_with_index(|x, i| (x, i)).drop_if(|(_, i)| empties.get(i) ?? False).map(|(x, _)| x)
		{
			fields: keep(fields.map(|f| { label: f.label, look: f.look })),
			rows: cells.map(keep),
			gaps: fields.map_with_index(|f, i| (f, i)).keep_if(|(f, i)| f.gap == Say and (empties.get(i) ?? False)).map(|(f, _)| f.label),
		}
	}

	gap_note : List(Str) -> Str
	gap_note = |labels| if labels.is_empty() {
		""
	} else {
		"Not recorded: ${Str.join_with(labels, ", ")}."
	}

	## Four empty columns of counters once took two thirds of a table.
	expect {
		fields = [ReportTable.words("Run", |r| Decode.text(r, "run")), ReportTable.number("Cycles", |r| Decode.text(r, "cycles")), ReportTable.remarks("Remarks", |_| "")]
		drawn = ReportTable.drawn_columns(fields, [[("run", "1")], [("run", "2")]])
		drawn.fields.map(|f| f.label) == ["Run"] and drawn.rows.map(|r| r.len()) == [1, 1] and ReportTable.gap_note(drawn.gaps) == "Not recorded: Cycles." and ReportTable.drawn_columns(fields, []).fields.len() == 3
	}

	look_class : ReportTable.Look -> Str
	look_class = |look| match look {
		Words => ""
		Code => "mono"
		Number => "num"
		Result => ""
	}

	view : List(Str), Signal(ctx, List(List(Str))) -> Elem(ctx)
	view = |headings, items| ReportTable.dynamic(
		Engine.const(headings),
		items,
		"Nothing was recorded.",
		ReportTable.plain_cell,
	)

	## Text that reads as one quantity: "1,234", "-3", "4.50 ms", "<1%".
	is_quantity : Str -> Bool
	is_quantity = |text| {
		bytes = text.to_utf8()
		digits = bytes.drop_if(|b| ['-', '+', '<', '>', '~'].contains(b))
		starts = match digits.first() {
			Ok(b) => b >= '0' and b <= '9'
			Err(_) => False
		}
		starts and text.split_on(" ").len() <= 2 and bytes.len() <= 28
	}

	## The columns that hold quantities in every filled cell.
	quantity_columns : List(List(ReportTable.Cell)) -> List(Bool)
	quantity_columns = |rows| {
		width = rows.fold(0.U64, |n, r| n.max(r.len()))
		List.repeat(False, width).map_with_index(
			|_, i| {
				filled = rows.map(|r| r.get(i) ?? { text: "", placeholder: True, href: "" }).drop_if(|c| c.placeholder or ["", "—"].contains(c.text))
				!filled.is_empty() and filled.all(|c| ReportTable.is_quantity(c.text))
			},
		)
	}

	## A table whose columns are known only at run time. Columns of numbers are
	## found from their contents.
	dynamic : Signal(ctx, List(Str)), Signal(ctx, List(List(a))), Str, (a -> ReportTable.Cell) -> Elem(ctx)
		where [a.is_eq : a, a -> Bool]
	dynamic = |headings, items, empty, render| {
		shown = ReportTable.dynamic_cells(headings, items, render)
		ReportTable.grid(shown.headings, shown.rows, empty, |cell| cell)
	}

	## The same table, for a caller that keeps its page.
	held_dynamic : ReportTable.Held(ctx, s), Signal(ctx, List(Str)), Signal(ctx, List(List(a))), Str, (a -> ReportTable.Cell) -> Elem(ctx)
		where [a.is_eq : a, a -> Bool, s.is_eq : s, s -> Bool]
	held_dynamic = |held, headings, items, empty, render| {
		shown = ReportTable.dynamic_cells(headings, items, render)
		ReportTable.held_grid(held, shown.headings, shown.rows, empty, |cell| cell)
	}

	dynamic_cells : Signal(ctx, List(Str)), Signal(ctx, List(List(a))), (a -> ReportTable.Cell) -> { headings : Signal(ctx, List({ label : Str, class : Str })), rows : Signal(ctx, List(List({ text : Str, class : Str, href : Str }))) }
		where [a.is_eq : a, a -> Bool]
	dynamic_cells = |headings, items, render| {
		shown = items.map(
			|rs| {
				cells = rs.map(|r| r.map(render))
				{ cells, numeric: ReportTable.quantity_columns(cells) }
			},
		)
		{
			headings: headings.map2(
				shown,
				|hs, t| hs.map_with_index(
					|label, i| {
						label,
						class: if t.numeric.get(i) ?? False {
							"num"
						} else {
							""
						},
					},
				),
			),
			rows: shown.map(
				|t| t.cells.map(
					|r| r.map_with_index(
						|c, i| {
							text: c.text,
							href: c.href,
							class: if c.placeholder {
								"muted mono"
							} else if t.numeric.get(i) ?? False {
								"num"
							} else {
								""
							},
						},
					),
				),
			),
		}
	}

	## What a table remembers, and where. A caller that keeps it in a state that
	## outlives the page brings the reader back to the same rows and cell. `name`
	## is the name that a cell with a link takes the focus under, or empty.
	Held(ctx, s) : {
		state : Engine.State(ctx, s),
		page : s -> U64,
		turn : s, U64 -> s,
		opened : s, ReportTable.Place -> s,
		name : ReportTable.Place -> Str,
	}

	## A cell of all the rows, not of those on one page.
	Place : { row : U64, column : U64 }

	page_rows = 30

	grid : Signal(ctx, List({ label : Str, class : Str })), Signal(ctx, List(List(a))), Str, (a -> { text : Str, class : Str, href : Str }) -> Elem(ctx)
		where [a.is_eq : a, a -> Bool]
	grid = |headings, items, empty, render| Engine.state(
		0.U64,
		|page| ReportTable.held_grid({ state: page, page: |at| at, turn: |_, to| to, opened: |at, _| at, name: |_| "" }, headings.lift(), items.lift(), empty, render),
	)

	## Keep the controls outside wide tables. Page indices may become stale
	## when a live report changes, so clamp before computing row offsets.
	held_grid : ReportTable.Held(ctx, s), Signal(ctx, List({ label : Str, class : Str })), Signal(ctx, List(List(a))), Str, (a -> { text : Str, class : Str, href : Str }) -> Elem(ctx)
		where [a.is_eq : a, a -> Bool, s.is_eq : s, s -> Bool]
	held_grid = |held, headings, items, empty, render| {
		state = held.state
		window = { rows: items, at: state.signal().map(held.page), names: headings.map(|hs| hs.map(|h| h.label)) }.Engine.Signal.map(
			|v| {
				(rs, i) = (v.rows, v.at)
				last = if rs.is_empty() {
					0
				} else {
					(rs.len() - 1) // ReportTable.page_rows
				}
				valid = i.min(last)
				start = valid * ReportTable.page_rows
				# Each cell knows its column, for a table that is shown as lists.
				display = rs.sublist({ start, len: ReportTable.page_rows }).map(|cells| cells.map_with_index(|content, n| { content, name: v.names.get(n) ?? "" }))
				{ display, index: valid, last, start, count: rs.len() }
			},
		)
		at_first = window.map(|w| w.index == 0)
		at_last = window.map(|w| w.index == w.last)
		Html.div(
			"",
			[
				Engine.when(
					window.map(|w| w.last > 0),
					|| Html.div(
						"toolbar",
						[
							Html.action_button(Engine.const("First"), at_first, [], state.update(|s| (held.turn)(s, 0))),
							Html.action_button(Engine.const("Previous"), at_first, [], state.update_by(window, |s, w| (held.turn)(s, w.index.max(1) - 1))),
							Html.p_s(window.map(|w| "Rows ${(w.start + 1).to_str()}–${(w.start + w.display.len()).to_str()} of ${w.count.to_str()}"), [Engine.class("muted"), Engine.attr("role", "status")]),
							Html.action_button(Engine.const("Next"), at_last, [], state.update_by(window, |s, w| (held.turn)(s, (w.index + 1).min(w.last)))),
							Html.action_button(Engine.const("Last"), at_last, [], state.update_by(window, |s, w| (held.turn)(s, w.last))),
						],
					),
					|| Engine.text(""),
				),
				Html.div(
					"suite-table-wrap",
					[
						Engine.element(
							"table",
							[Engine.class("suite-table")],
							[
								Engine.element(
									"thead",
									[],
									[
										Engine.element(
											"tr",
											[],
											[
												Engine.each(
													headings.map(|hs| Engine.Rows.distinct(hs.map_with_index(|h, i| { label: h.label, class: h.class, id: i.to_str() }), |h| h.id)),
													|h| Engine.element("th", [Engine.attr("scope", "col"), Engine.class_s(h.field(|v| v.class))], [Engine.text_s(h.field(|v| v.label))]),
												),
											],
										),
									],
								),
								Engine.element(
									"tbody",
									[],
									[
										Engine.each(
											window.map(|w| Engine.Rows.distinct(w.display.map_with_index(|cells, i| { cells, row: w.start + i, id: i.to_str() }), |e| e.id)),
											|entry| Engine.element(
												"tr",
												[],
												[
													Engine.each(
														entry.field(|e| Engine.Rows.distinct(e.cells.map_with_index(|c, i| { content: render(c.content), name: c.name, place: { row: e.row, column: i }, id: i.to_str() }), |cell| cell.id)),
														|cell| Engine.element(
															"td",
															[
																Engine.class_s(cell.field(|c| c.content.class)),
																Engine.attr_s("data-column", cell.field(|c| c.name)),
															],
															[
																Engine.when(
																	cell.field(|c| c.content.href.is_empty()),
																	|| Engine.text_s(cell.field(|c| c.content.text)),
																	|| Engine.element("a", [Engine.attr_s("href", cell.field(|c| c.content.href)), Engine.ref_s(cell.field(|c| (held.name)(c.place))), Engine.test_id_s(cell.field(|c| (held.name)(c.place))), Engine.on("click", state.lift_row().lift_row().update_by(cell.field(|c| c.place), |s, place| (held.opened)(s, place)))], [Engine.text_s(cell.field(|c| c.content.text))]),
																),
															],
														),
													),
												],
											),
										),
									],
								),
							],
						),
					],
				),
				Engine.when(items.map(|rs| rs.is_empty()), || Html.p(empty, "muted"), || Engine.text("")),
			],
		)
	}

	## Columns whose cells are ready to show. A column of numbers is found
	## from its contents.
	named : ReportTable.Title, List(ReportTable.Column), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	named = |title, columns, items| {
		(name, heading) = match title {
			Titled(text) => (text, Html.h3(text, ""))
			Called(text) => (text, Engine.text(""))
		}
		drawn = items.map(|rs| ReportTable.drawn_columns(columns.map(|c| { ..ReportTable.words(c.label, |r| Decode.text(r, c.key)), gap: c.gap }), rs))
		Html.section(
			name,
			"suite-table-section",
			[
				heading,
				ReportTable.dynamic(
					drawn.map(|d| d.fields.map(|f| f.label)),
					drawn.map(|d| d.rows.map(|r| r.map(|c| c.words.text))),
					"Nothing was recorded.",
					ReportTable.plain_cell,
				),
				Html.p_s(drawn.map(|d| ReportTable.gap_note(d.gaps)), [Engine.class("check-note")]),
			],
		)
	}

	plain_cell : Str -> ReportTable.Cell
	plain_cell = |value| {
		text: if value.is_empty() {
			"—"
		} else {
			value
		},
		placeholder: False,
		href: "",
	}

	expect ["1,234", "-3", "4.50 ms", "<1%", "12%", "0"].all(ReportTable.is_quantity)
	expect ["", "—", "Main.sort", "3 of the 4 cases", "a1"].all(|text| !ReportTable.is_quantity(text))

	## A blank does not stop a column from lining up, and one word does.
	expect {
		cell = |text| { text, placeholder: False, href: "" }
		ReportTable.quantity_columns([[cell("12 ms"), cell("4")], [cell("—"), cell("none")]]) == [True, False]
	}
}
