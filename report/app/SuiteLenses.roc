import pf.Engine exposing [Elem, Signal]
import pf.Html

## Tabs. The arrow keys move between them, and the chosen one is announced.
SuiteLenses := [].{
	Tab(ctx) : { id : Str, label : Str, hidden : Signal(ctx, Bool) }

	left = Engine.Chord.plain("ArrowLeft")
	right = Engine.Chord.plain("ArrowRight")

	bar : List(Str), Signal(ctx, Str), Engine.State(ctx, Str), List(Elem(ctx)) -> Elem(ctx)
	bar = |names, shown, lens, controls| Html.div("bench-lens-bar", [
		SuiteLenses.strip({
			label: "Views",
			group: names.first() ?? "views",
			tabs: names.map(|name| { id: name, label: name, hidden: Engine.const(False) }),
			current: shown,
			click: |name| lens.update(|_| name),
			key: lens.set_value_by(shown, |_, current, press| SuiteLenses.beside(names, current, press.heard == SuiteLenses.right)),
		}),
		Html.div("suite-lens-context", controls),
	])

	strip : {
		label : Str,
		group : Str,
		tabs : List(SuiteLenses.Tab(ctx)),
		current : Signal(ctx, Str),
		click : (Str -> Engine.HandlerOf(ctx, Engine.Click)),
		key : Engine.HandlerOf(ctx, Engine.Key),
	} -> Elem(ctx)
	strip = |props| Html.div("", [
		# Focus follows the chosen tab, so a second arrow press moves on.
		Engine.watch_changes(props.current, |id| [Engine.command(Focus("tab-${props.group}-${id}"))], Engine.ignore({})),
		Html.div_attrs(
			[
				Engine.class("tabs"),
				Engine.attr("role", "tablist"),
				Html.aria_label(props.label),
				Engine.on_key({ keymap: Engine.const(Engine.Keymap.prevent([SuiteLenses.left, SuiteLenses.right])) }, props.key),
			],
			props.tabs.map(|tab| Engine.when(tab.hidden.map(|h| !h), || Html.button(tab.label, [
				Engine.attr("role", "tab"),
				Engine.ref("tab-${props.group}-${tab.id}"),
				Engine.class_s(props.current.map(|current| if current == tab.id { "tab active" } else { "tab" })),
				Engine.attr_s("aria-selected", props.current.map(|current| if current == tab.id { "true" } else { "false" })),
				Engine.attr_s("tabindex", props.current.map(|current| if current == tab.id { "0" } else { "-1" })),
			], (props.click)(tab.id)), || Engine.text(""))),
		),
	])

	beside : List(Str), Str, Bool -> Str
	beside = |ids, current, forward| {
		at = ids.find_first_index(|id| id == current) ?? 0
		count = ids.len().max(1)
		step = if forward { 1 } else { count - 1 }
		ids.get((at + step) % count) ?? current
	}

	expect SuiteLenses.beside(["a", "b", "c"], "a", True) == "b" and SuiteLenses.beside(["a", "b", "c"], "a", False) == "c" and SuiteLenses.beside(["a", "b", "c"], "c", True) == "a"
	expect SuiteLenses.beside([], "a", True) == "a"
}
