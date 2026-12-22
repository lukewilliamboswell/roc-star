import pf.Engine exposing [Elem, Signal]
import pf.Html
import Decode
import Outcome

## The one table. Words wrap between words, codes and numbers stay on one
## line, a column of numbers lines up on the right, and a table that is wider
## than the page scrolls inside its own box.
ReportTable := [].{
	Column : { key : Str, label : Str }

	column : Str, Str -> ReportTable.Column
	column = |key, label| { key, label }

	Cell : { text : Str, placeholder : Bool }

	## `Words` wraps, `Code` is monospaced, `Number` lines up on the right and
	## `Result` is a recorded outcome with its tone.
	Look : [Words, Code, Number, Result]
	Field : { label : Str, look : ReportTable.Look, read : Decode.Row -> Outcome.Words }

	words : Str, (Decode.Row -> Str) -> ReportTable.Field
	words = |label, read| { label, look: Words, read: |r| { text: read(r), tone: Neutral } }

	code : Str, (Decode.Row -> Str) -> ReportTable.Field
	code = |label, read| { label, look: Code, read: |r| { text: read(r), tone: Neutral } }

	number : Str, (Decode.Row -> Str) -> ReportTable.Field
	number = |label, read| { label, look: Number, read: |r| { text: read(r), tone: Neutral } }

	result : Str, (Decode.Row -> Outcome.Words) -> ReportTable.Field
	result = |label, read| { label, look: Result, read }

	typed : Str, List(ReportTable.Field), Signal(ctx, List(Decode.Row)), Str -> Elem(ctx)
	typed = |title, fields, items, empty| Html.section(
		title,
		"suite-table-section",
		[
			Html.h3(title, ""),
			ReportTable.grid(
				Engine.const(
					fields.map(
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
				items.map(
					|rs| rs.map(
						|r| fields.map(
							|f| {
								cell = (f.read)(r)
								blank = cell.text.is_empty()
								tone = if f.look == Result and !blank {
									" suite-result ${Outcome.tone_class(cell.tone)}"
								} else {
									""
								}
								{
									text: if blank {
										"—"
									} else {
										cell.text
									},
									class: "${ReportTable.look_class(f.look)}${tone}",
								}
							},
						),
					),
				),
				empty,
				|cell| cell,
			),
		],
	)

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
		|value| {
			text: if value.is_empty() {
				"—"
			} else {
				value
			},
			placeholder: False,
		},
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
				filled = rows.map(|r| r.get(i) ?? { text: "", placeholder: True }).drop_if(|c| c.placeholder or ["", "—"].contains(c.text))
				!filled.is_empty() and filled.all(|c| ReportTable.is_quantity(c.text))
			},
		)
	}

	## A table whose columns are known only at run time. Columns of numbers are
	## found from their contents.
	dynamic : Signal(ctx, List(Str)), Signal(ctx, List(List(a))), Str, (a -> ReportTable.Cell) -> Elem(ctx)
		where [a.is_eq : a, a -> Bool]
	dynamic = |headings, items, empty, render| {
		shown = items.map(
			|rs| {
				cells = rs.map(|r| r.map(render))
				{ cells, numeric: ReportTable.quantity_columns(cells) }
			},
		)
		ReportTable.grid(
			headings.map2(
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
			shown.map(
				|t| t.cells.map(
					|r| r.map_with_index(
						|c, i| {
							text: c.text,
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
			empty,
			|cell| cell,
		)
	}

	## Keep the controls outside wide tables. Page indices may become stale
	## when a live report changes, so clamp before computing row offsets.
	grid : Signal(ctx, List({ label : Str, class : Str })), Signal(ctx, List(List(a))), Str, (a -> { text : Str, class : Str }) -> Elem(ctx)
		where [a.is_eq : a, a -> Bool]
	grid = |headings, items, empty, render| Engine.state(
		0.U64,
		|page| {
			all = items.lift()
			window = all.map2(
				page.signal(),
				|rs, i| {
					last = if rs.is_empty() {
						0
					} else {
						(rs.len() - 1) // 30
					}
					valid = i.min(last)
					start = valid * 30
					display = rs.sublist({ start, len: 30 })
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
								Html.action_button(Engine.const("First"), at_first, [], page.update(|_| 0)),
								Html.action_button(Engine.const("Previous"), at_first, [], page.update_by(window, |_, w| w.index.max(1) - 1)),
								Html.p_s(window.map(|w| "Rows ${(w.start + 1).to_str()}–${(w.start + w.display.len()).to_str()} of ${w.count.to_str()}"), [Engine.class("muted"), Engine.attr("role", "status")]),
								Html.action_button(Engine.const("Next"), at_last, [], page.update_by(window, |_, w| (w.index + 1).min(w.last))),
								Html.action_button(Engine.const("Last"), at_last, [], page.update_by(window, |_, w| w.last)),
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
														headings.lift().map(|hs| Engine.Rows.distinct(hs.map_with_index(|h, i| { label: h.label, class: h.class, id: i.to_str() }), |h| h.id)),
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
												window.map(|w| Engine.Rows.distinct(w.display.map_with_index(|cells, i| { cells, id: i.to_str() }), |e| e.id)),
												|entry| Engine.element(
													"tr",
													[],
													[
														Engine.each(
															entry.field(|e| Engine.Rows.distinct(e.cells.map_with_index(|content, i| { content: render(content), id: i.to_str() }), |cell| cell.id)),
															|cell| Engine.element(
																"td",
																[
																	Engine.class_s(cell.field(|c| c.content.class)),
																],
																[Engine.text_s(cell.field(|c| c.content.text))],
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
					Engine.when(all.map(|rs| rs.is_empty()), || Html.p(empty, "muted"), || Engine.text("")),
				],
			)
		},
	)

	named : Str, List(ReportTable.Column), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	named = |title, columns, items| Html.section(
		title,
		"suite-panel",
		[
			Html.h3(title, ""),
			ReportTable.view(columns.map(|c| c.label), items.map(|rs| rs.map(|r| columns.map(|c| Decode.text(r, c.key))))),
		],
	)

	expect ["1,234", "-3", "4.50 ms", "<1%", "12%", "0"].all(ReportTable.is_quantity)
	expect ["", "—", "Main.sort", "3 of the 4 cases", "a1"].all(|text| !ReportTable.is_quantity(text))

	## A blank does not stop a column from lining up, and one word does.
	expect {
		cell = |text| { text, placeholder: False }
		ReportTable.quantity_columns([[cell("12 ms"), cell("4")], [cell("—"), cell("none")]]) == [True, False]
	}
}
