import pf.Engine exposing [Elem, Signal]
import pf.Html
import pf.Clipboard
import Decode
import Outcome

## The order of a benchmark or profile page: the evidence, what to do next,
## what was not checked, then details. `body` takes the same fields as
## `CheckPage.body`, except the address of the open detail.
MeasurePage := [].{
	Subject : { kind : Str, id : Str }
	Detail(ctx) : { id : Str, label : Str, hidden : Signal(ctx, Bool), body : (() -> Elem(ctx)) }

	Body(ctx) : {
		data : Signal(ctx, Decode.Slice),
		row : Signal(ctx, Decode.Row),
		evidence_title : Signal(ctx, Str),
		evidence : List(Elem(ctx)),
		subjects : Signal(ctx, List(MeasurePage.Subject)),
		next : List(Elem(ctx)),
		details : List(MeasurePage.Detail(ctx)),
	}

	body : MeasurePage.Body(ctx) -> Elem(ctx)
	body = |props| {
		gaps = props.data.map2(props.row, Outcome.unchecked)
		commands = props.data.map2(props.subjects, MeasurePage.commands_for)
		Html.div(
			"check-page",
			[
				MeasurePage.part("check-evidence", props.evidence_title, props.evidence),
				MeasurePage.part("check-next", Engine.const("What to do next"), [MeasurePage.command_list(commands)].concat(props.next)),
				MeasurePage.part(
					"check-unchecked",
					Engine.const("What was not checked"),
					[
						Engine.when(
							gaps.map(|xs| xs.is_empty()),
							|| Html.p_s(
								props.row.map(
									|r| if Decode.text(r, "trust_level") == "full" {
										"The recording lists nothing that was left out."
									} else {
										"This result has limits, but the recording does not say which. The notes below may."
									},
								),
								[],
							),
							|| Engine.element("ul", [Engine.class("check-list")], [Engine.each(gaps.map(|xs| Engine.Rows.by_position(xs)), |gap| Engine.element("li", [], [Engine.text_s(gap.item().map(|t| t.replace_each("`", "")))]))]),
						),
					],
				),
				MeasurePage.part(
					"check-details",
					Engine.const("Details"),
					props.details.map(
						|d| Engine.when(
							d.hidden,
							|| Engine.text(""),
							|| Engine.element("details", [Engine.class("suite-lens-details")], [Engine.element("summary", [], [Engine.text(d.label)]), (d.body)()]),
						),
					),
				),
			],
		)
	}

	part : Str, Signal(ctx, Str), List(Elem(ctx)) -> Elem(ctx)
	part = |id, title, children| Engine.element("section", [Engine.class("check-section"), Engine.test_id(id)], [Engine.element("h2", [], [Engine.text_s(title)]), Html.div("suite-lenses", children)])

	## The commands of the chosen things, then those of the whole target.
	commands_for : Decode.Slice, List(MeasurePage.Subject) -> List(Decode.Row)
	commands_for = |data, subjects| {
		rows = Decode.rows(data, "commands")
		chosen = subjects.map(|s| rows.keep_if(|r| Decode.text(r, "subject_kind") == s.kind and Decode.text(r, "subject_id") == s.id)).join()
		chosen.concat(rows.keep_if(|r| Decode.text(r, "subject_kind") == "target"))
	}

	command_list : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	command_list = |rows| Engine.state(
		{ box: Engine.outbox({}), said: "" },
		|state| Html.div(
			"check-commands",
			[
				Engine.on_post(
					state.signal().map(|s| s.box),
					|text| [Clipboard.text(text)],
					state.on_result(
						|s, _, result| {
							..s,
							said: if result.is_ok() {
								"Copied."
							} else {
								"The browser blocked the copy. Select the text to copy it."
							},
						},
					),
				),
				Engine.each(
					rows.lift().map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "command_id"))),
					|entry| Html.div(
						"check-command",
						[
							Html.div(
								"check-command-head",
								[
									Engine.element(
										"h3",
										[],
										[
											Engine.text_s(
												entry.field(
													|r| "${Decode.text(r, "label")} (${
														if Decode.text(r, "shell") == "powershell" {
															"PowerShell"
														} else {
															"Bash"
														}
													})",
												),
											),
										],
									),
									Html.button("Copy", [Engine.class("small")], state.lift_row().update_by(entry.field(|r| Decode.text(r, "text")), |s, text| { box: s.box.post(text), said: "" })),
								],
							),
							Html.pre_s(entry.field(|r| Decode.text(r, "text")), [Engine.class("check-command-text")]),
						],
					),
				),
				Engine.when(rows.lift().map(|rs| rs.is_empty()), || Html.p("This recording has no command for this check.", "muted"), || Engine.text("")),
				Html.p_s(state.signal().map(|s| s.said), [Engine.class("muted"), Engine.attr("role", "status")]),
			],
		),
	)
}

## A page offers the commands of what is selected, then those of the target.
expect {
	command = |id, kind, subject| [("command_id", id), ("subject_kind", kind), ("subject_id", subject)]
	data = [("commands", [command("1", "target", "3"), command("2", "witness", "7"), command("3", "witness", "8")])]
	MeasurePage.commands_for(data, [{ kind: "witness", id: "7" }]).map(|r| Decode.text(r, "command_id")) == ["2", "1"]
}
