import pf.Engine exposing [Elem, Signal]
import pf.Html

## Tabs. The arrow keys move between them, and the chosen one is announced.
SuiteLenses := [].{
	Tab(ctx) : { id : Str, label : Str, hidden : Signal(ctx, Bool) }

	left = Engine.Chord.plain("ArrowLeft")
	right = Engine.Chord.plain("ArrowRight")

	## The names by which a tab and its panel point at each other. The panel is
	## one element, whichever tab fills it.
	tab_id : Str, Str -> Str
	tab_id = |group, id| "tab-${group}-${id}"

	panel_id : Str -> Str
	panel_id = |group| "panel-${group}"

	strip : {
		label : Str,
		group : Str,

		## What the tabs belong to. The focus does not follow a tab that changes
		## because another check is shown.
		of : Signal(ctx, Str),
		tabs : List(SuiteLenses.Tab(ctx)),
		current : Signal(ctx, Str),
		click : (Str -> Engine.HandlerOf(ctx, Engine.Click)),
		key : Engine.HandlerOf(ctx, Engine.Key),
	} -> Elem(ctx)
	strip = |props| Html.div(
		"",
		[
			# Focus follows the chosen tab, so a second arrow press moves on.
			Engine.remount_on(props.of, || Engine.watch_changes(props.current, |id| [Engine.command(Focus(SuiteLenses.tab_id(props.group, id)))], Engine.ignore({}))),
			Html.div_attrs(
				[
					Engine.class("tabs"),
					Engine.attr("role", "tablist"),
					Html.aria_label(props.label),
					Engine.on_key({ keymap: Engine.const(Engine.Keymap.prevent([SuiteLenses.left, SuiteLenses.right])) }, props.key),
				],
				props.tabs.map(
					|tab| Engine.when(
						tab.hidden.map(|h| !h),
						|| Html.button(
							tab.label,
							[
								Engine.attr("role", "tab"),
								Engine.ref(SuiteLenses.tab_id(props.group, tab.id)),
								Engine.attr("id", SuiteLenses.tab_id(props.group, tab.id)),
								Engine.attr("aria-controls", SuiteLenses.panel_id(props.group)),
								Engine.class_s(
									props.current.map(
										|current| if current == tab.id {
											"tab active"
										} else {
											"tab"
										},
									),
								),
								Engine.attr_s(
									"aria-selected",
									props.current.map(
										|current| if current == tab.id {
											"true"
										} else {
											"false"
										},
									),
								),
								Engine.attr_s(
									"tabindex",
									props.current.map(
										|current| if current == tab.id {
											"0"
										} else {
											"-1"
										},
									),
								),
							],
							(props.click)(tab.id),
						),
						|| Engine.text(""),
					),
				),
			),
		],
	)

	beside : List(Str), Str, Bool -> Str
	beside = |ids, current, forward| {
		at = ids.find_first_index(|id| id == current) ?? 0
		count = ids.len().max(1)
		step = if forward {
			1
		} else {
			count - 1
		}
		ids.get((at + step) % count) ?? current
	}

	expect SuiteLenses.beside(["a", "b", "c"], "a", True) == "b" and SuiteLenses.beside(["a", "b", "c"], "a", False) == "c" and SuiteLenses.beside(["a", "b", "c"], "c", True) == "a"
	expect SuiteLenses.beside([], "a", True) == "a"
}
