import pf.Engine exposing [Elem, Signal]
import pf.Html
import Decode

ReportTable := [].{
	Column : { key : Str, label : Str }

	column : Str, Str -> ReportTable.Column
	column = |key, label| { key, label }

	Cell : { text : Str, placeholder : Bool }

	view : List(Str), Signal(ctx, List(List(Str))) -> Elem(ctx)
	view = |headings, items| ReportTable.dynamic(Engine.const(headings), items, "No measurements recorded.", |value| {
		text: if value.is_empty() { "—" } else { value },
		placeholder: False,
	})

	## Keep the controls outside wide tables. Page indices may become stale
	## when a live report changes, so clamp before computing row offsets.
	dynamic : Signal(ctx, List(Str)), Signal(ctx, List(List(a))), Str, (a -> ReportTable.Cell) -> Elem(ctx)
		where [a.is_eq : a, a -> Bool]
	dynamic = |headings, items, empty, render| Engine.state(0.U64, |page| {
		all = items.lift()
		window = all.map2(page.signal(), |rs, i| {
			last = if rs.is_empty() { 0 } else { (rs.len() - 1) // 30 }
			valid = i.min(last)
			start = valid * 30
			display = rs.sublist({ start, len: 30 })
			{ display, index: valid, last, start, count: rs.len() }
		})
		at_first = window.map(|w| w.index == 0)
		at_last = window.map(|w| w.index == w.last)
		Html.div("", [
			Engine.when(window.map(|w| w.last > 0), || Html.div("toolbar", [
				Html.action_button(Engine.const("First"), at_first, [], page.update(|_| 0)),
				Html.action_button(Engine.const("Previous"), at_first, [], page.update_by(window, |_, w| w.index.max(1) - 1)),
				Html.p_s(window.map(|w| "Rows ${(w.start + 1).to_str()}–${(w.start + w.display.len()).to_str()} of ${w.count.to_str()}"), [Engine.class("muted"), Engine.attr("role", "status")]),
				Html.action_button(Engine.const("Next"), at_last, [], page.update_by(window, |_, w| (w.index + 1).min(w.last))),
				Html.action_button(Engine.const("Last"), at_last, [], page.update_by(window, |_, w| w.last)),
			]), || Engine.text("")),
			Html.div("suite-table-wrap", [
				Engine.element("table", [Engine.class("suite-table")], [
					Engine.element("thead", [], [
						Engine.element("tr", [], [
							Engine.each(
								headings.lift().map(|hs| Engine.Rows.distinct(hs.map_with_index(|label, i| { label, id: i.to_str() }), |h| h.id)),
								|h| Engine.element("th", [Engine.attr("scope", "col")], [Engine.text_s(h.field(|v| v.label))]),
							),
						]),
					]),
					Engine.element("tbody", [], [
						Engine.each(
							window.map(|w| Engine.Rows.distinct(w.display.map_with_index(|cells, i| { cells, id: i.to_str() }), |e| e.id)),
							|entry| Engine.element("tr", [], [
								Engine.each(
									entry.field(|e| Engine.Rows.distinct(e.cells.map_with_index(|content, i| { content: render(content), id: i.to_str() }), |cell| cell.id)),
									|cell| Engine.element("td", [
										Engine.class_s(cell.field(|c| if c.content.placeholder { "muted mono" } else { "" })),
									], [Engine.text_s(cell.field(|c| c.content.text))]),
								),
							]),
						),
					]),
				]),
			]),
			Engine.when(all.map(|rs| rs.is_empty()), || Html.p(empty, "muted"), || Engine.text("")),
		])
	})

	named : Str, List(ReportTable.Column), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	named = |title, columns, items| Html.section(title, "suite-panel", [
		Html.h3(title, ""),
		ReportTable.view(columns.map(|c| c.label), items.map(|rs| rs.map(|r| columns.map(|c| Decode.text(r, c.key))))),
	])
}
