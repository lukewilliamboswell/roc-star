import pf.Engine exposing [Elem, File, Signal]
import pf.Html
import pf.Clipboard
import Api
import Decode
import Fmt
import Live
import ReportTable
import SliceUi

WitnessView := [].{

	## One saved input. The answer for the check holds those it is likely to
	## show; any other is asked for when it is chosen.
	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	view = |data, token, id| WitnessView.render(data, token, id, False)

	preview : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	preview = |data, token, id| WitnessView.render(data, token, id, True)

	format_bigint_value : Str -> Str
	format_bigint_value = |raw| {
		obj = Decode.object_text(raw)
		big = Decode.text(obj, "#bigint")
		if !big.is_empty() {
			big
		} else {
			raw
		}
	}

	format_state_json : Str -> Str
	format_state_json = |raw| {
		fields = Decode.object_text(raw)
		if fields.is_empty() {
			raw
		} else {
			Str.join_with(fields.map(|(k, v)| "${k} = ${WitnessView.format_bigint_value(v)}"), ", ")
		}
	}

	TraceSummary : { is_trace : Bool, summary : Str, snapshot_mode : Bool, rows : List(Decode.Row) }

	parse_recording : Str -> WitnessView.TraceSummary
	parse_recording = |text| {
		lines = text.split_on("\n").drop_if(|l| l.trim().is_empty())
		first = lines.first() ?? ""
		if !first.starts_with("{\"recording\":") {
			return { is_trace: False, summary: "", snapshot_mode: False, rows: [] }
		}
		header = Decode.object_text(first)
		rec = Decode.object_text(Decode.text(header, "recording"))
		meta = Decode.object_text(Decode.text(rec, "meta"))
		loop_idx = Decode.text(meta, "itf_loop")
		sync_mode = Decode.text(meta, "sync_mode")
		snapshot_mode = sync_mode == "snapshot"
		rows = lines.drop_first(1).map(
			|line| {
				obj = Decode.object_text(line)
				seq = Decode.text(obj, "seq")
				state_raw = Decode.text(obj, "state")
				state_fmt = if state_raw.is_empty() {
					Decode.text(obj, "payload")
				} else {
					WitnessView.format_state_json(state_raw)
				}
				ev_raw = Decode.text(obj, "event")
				kind_raw = Decode.text(obj, "kind")
				ev_fmt = if !ev_raw.is_empty() {
					ev_raw
				} else if !kind_raw.is_empty() {
					kind_raw
				} else {
					"—"
				}
				in_loop = Decode.text(obj, "in_loop") == "1"
				note = if in_loop {
					"Repeats"
				} else {
					""
				}
				[("seq", seq), ("event", ev_fmt), ("state", state_fmt), ("note", note)]
			},
		)
		parts = [
			Fmt.plural(rows.len(), "state", "states"),
			if loop_idx.is_empty() {
				""
			} else {
				"the last states repeat from state ${loop_idx}"
			},
			if snapshot_mode {
				"compared as whole states"
			} else {
				""
			},
		].drop_if(Str.is_empty)
		{ is_trace: True, summary: Str.join_with(parts, " · "), snapshot_mode, rows }
	}

	copy_text : Signal(ctx, Str) -> Elem(ctx)
	copy_text = |text| Engine.state(
		{ box: Engine.outbox({}), notice: "" },
		|copied| Html.div(
			"toolbar",
			[
				Html.button("Copy text", [], copied.update_by(text.lift(), |s, t| { box: s.box.post(t), notice: "" })),
				Html.span_s(copied.signal().map(|s| s.notice), [Engine.class("muted"), Engine.attr("role", "status")]),
				Engine.on_post(
					copied.signal().map(|s| s.box),
					|t| [Clipboard.text(t)],
					copied.on_result(
						|s, _, res| {
							{
								..s,
								notice: if res.is_ok() {
									"Copied."
								} else {
									"The browser blocked the copy. Select the text to copy it."
								},
							}
						},
					),
				),
			],
		),
	)

	render : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Bool -> Elem(ctx)
	render = |data, token, id, compact| {
		sent = data.map2(id, |d, n| Decode.rows(d, "witnesses").find_first(|r| Decode.text(r, "witness_id") == n) ?? [])
		Engine.when(
			id.map(|n| !n.is_empty()),
			|| Engine.remount_on(
				id,
				|| Engine.when(
					sent.map(|r| !r.is_empty()),
					|| WitnessView.input(sent, token, id, compact),
					|| Api.slice(token, id.map(|n| "/api/witness/${n}"), |answer| WitnessView.input(answer.map(|d| Decode.first(d, "witness")), token.lift(), id.lift(), compact)),
				),
			),
			|| Engine.text(""),
		)
	}

	input : Signal(ctx, Decode.Row), Signal(ctx, Str), Signal(ctx, Str), Bool -> Elem(ctx)
	input = |found, token, id, compact| {
		row = found.map(
			|r| {
				size_txt = match Decode.number(r, "byte_len") {
					Ok(n) => Fmt.unit(n, "bytes")
					Err(_) => Decode.text(r, "byte_len")
				}
				r.append(("size_fmt", size_txt))
			},
		)
		shown_sig = row.map(|r| Decode.text(r, "shown_text"))
		has_text = shown_sig.map(|t| !t.is_empty())
		parsed = shown_sig.map(WitnessView.parse_recording)
		details = SliceUi.detail("Saved input", row, [ReportTable.column("size_fmt", "Size"), ReportTable.column("sha256", "SHA-256"), ReportTable.column("hex_preview", "First 256 bytes in hex")])
		excerpt = Html.div(
			"",
			[
				Html.pre_s(shown_sig, [Engine.class("suite-source suite-witness-text")]),
				Engine.when(has_text, || WitnessView.copy_text(shown_sig), || Engine.text("")),
			],
		)
		save = WitnessView.download(token, id)
		trace_view = Engine.when(
			parsed.map(|p| p.is_trace),
			|| Html.div(
				"suite-lenses",
				[
					Html.p_s(parsed.map(|p| p.summary), [Engine.class("muted")]),
					ReportTable.named(
						Called("Recorded states"),
						[
							ReportTable.column("seq", "Step"),
							ReportTable.column("event", "Event"),
							ReportTable.column("state", "State"),
							ReportTable.quiet("note", "Remarks"),
						],
						parsed.map(|p| p.rows),
					),
					Engine.element(
						"details",
						[],
						[
							Engine.element("summary", [], [Engine.text("The recording as text")]),
							excerpt,
						],
					),
				],
			),
			|| Engine.when(
				has_text,
				|| excerpt,
				|| Engine.text(""),
			),
		)
		bytes_block = Engine.when(
			has_text,
			|| Engine.element(
				"details",
				[],
				[
					Engine.element("summary", [], [Engine.text("Size, hash and raw bytes")]),
					details,
					save,
				],
			),
			|| Html.div("", [details, save]),
		)
		if compact {
			Html.div("suite-witness-preview", [trace_view, bytes_block])
		} else {
			Html.div("suite-panel", [trace_view, bytes_block])
		}
	}

	Download : [Waiting, Failed, Ready(File)]

	download : Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	download = |token, id| Engine.state(
		{ serial: 0.U64, result: Waiting, saves: Engine.outbox({}) },
		|state| {
			control = state.signal()
			request = { serial: control.map(|r| r.serial), token: token.lift(), id: id.lift() }.Engine.Signal
			Html.div(
				"toolbar",
				[
					Engine.keep_current(
						request,
						|r| if r.serial == 0 {
							[]
						} else {
							[Engine.fetch({ url: "/api/witness/${r.id}/raw", headers: [(Live.token_header, r.token)] })]
						},
						state.on_result(
							|held, _, answer| {
								result = match answer {
									Ok(r) => if r.status == 200 {
										Ready(r.body)
									} else {
										Failed
									}
									Err(_) => Failed
								}
								{ ..held, result }
							},
						),
					),
					Engine.on_post(control.map(|r| r.saves), |(file, file_name)| [Engine.command(File.download(file, { name: Named(file_name) }))], Engine.ignore({})),
					Engine.switch(
						control.map(
							|r| match r.result {
								Waiting => "prepare"
								Failed => "retry"
								Ready(_) => "save"
							},
						),
						["prepare", "retry", "save"],
						|mode|
							if mode == "save" {
								Html.button(
									"Save the raw input",
									[],
									state.update_by(
										id.lift(),
										|r, witness| match r.result {
											Ready(file) => { ..r, saves: r.saves.post((file, "witness-${witness}.bin")) }
											_ => r
										},
									),
								)
							} else {
								Html.button(
									if mode == "retry" {
										"Try the download again"
									} else {
										"Download the raw input"
									},
									[],
									state.update(|r| { ..r, serial: r.serial + 1 }),
								)
							},
					),
				],
			)
		},
	)
}
