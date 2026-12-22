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
	view = |data, token, id| WitnessView.render(data, token, id, Whole)

	preview : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	preview = |data, token, id| WitnessView.render(data, token, id, Preview)

	## The input as rows of figures, for a page that draws its bytes above.
	below_picture : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	below_picture = |data, token, id| WitnessView.render(data, token, id, Rows)

	Look : [Whole, Preview, Rows]

	## The saved input `id`, where the answer for the check holds it.
	sent : Decode.Slice, Str -> Decode.Row
	sent = |data, id| Decode.rows(data, "witnesses").find_first(|r| Decode.text(r, "witness_id") == id) ?? []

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

	## The recorded bytes that the page holds, two hex digits each.
	hex_pairs : Str -> List(Str)
	hex_pairs = |hex| {
		digits = hex.to_utf8()
		var $pairs = []
		var $at = 0.U64
		while $at + 1 < digits.len() {
			$pairs = $pairs.append(Str.from_utf8_lossy(digits.drop_first($at).take_first(2)))
			$at = $at + 2
		}
		$pairs
	}

	byte_of : Str -> U8
	byte_of = |pair| pair.to_utf8().fold(
		0,
		|n, d| n.times_wrap(16).plus_wrap(
			if d >= 'a' {
				d.minus_wrap('a').plus_wrap(10)
			} else {
				d.minus_wrap('0')
			},
		),
	)

	## Bytes as text with nothing hidden: a printable character stands for
	## itself, any other byte is `\x` and two hex digits.
	escaped : List(Str) -> Str
	escaped = |pairs| Str.join_with(
		pairs.map(
			|pair| {
				b = WitnessView.byte_of(pair)
				if b == '\\' {
					"\\\\"
				} else if b >= 32 and b < 127 {
					Str.from_utf8_lossy([b])
				} else {
					"\\x${pair}"
				}
			},
		),
		"",
	)

	expect WitnessView.escaped(WitnessView.hex_pairs("524f432101000000000a5c")) == "ROC!\\x01\\x00\\x00\\x00\\x00\\x0a\\\\"

	## What the page says about one saved input. `text` can be copied and typed
	## again without a loss, `bytes` cannot be mistaken for text.
	Shown : { size : Str, note : Str, text : Str, bytes : Str, hex : Str }

	## A text that a reader can copy by eye.
	is_plain : Str -> Bool
	is_plain = |text| text == text.trim() and !text.contains("�") and !text.to_utf8().any(WitnessView.is_control)

	is_control : U8 -> Bool
	is_control = |b| (b < 32 and b != 10) or b == 127

	digit : U8 -> U8
	digit = |n| if n < 10 {
		n.plus_wrap('0')
	} else {
		n.minus_wrap(10).plus_wrap('a')
	}

	## The most bytes to draw one by one.
	most_cells = 32

	Cell : { hex : Str, text : Str }

	## The bytes of a short input: those of the value, or
	## the saved ones where they are the value. None where a byte was lost.
	cells : Decode.Row -> List(WitnessView.Cell)
	cells = |r| {
		look = WitnessView.shown(r)
		told = Decode.text(r, "shown_text")
		bytes = if told.contains("�") {
			[]
		} else if !look.text.is_empty() {
			look.text.to_utf8()
		} else if look.bytes.is_empty() {
			[]
		} else if look.size.starts_with("Stored as") {
			told.to_utf8()
		} else if look.hex.count_utf8_bytes() == Decode.uint(r, "byte_len") * 2 {
			WitnessView.hex_pairs(look.hex).map(WitnessView.byte_of)
		} else {
			[]
		}
		if bytes.len() > WitnessView.most_cells {
			[]
		} else {
			bytes.map(
				|b| {
					hex: Str.from_utf8_lossy([WitnessView.digit(b // 16), WitnessView.digit(b % 16)]),
					text: if b > 32 and b < 127 {
						Str.from_utf8_lossy([b])
					} else {
						"·"
					},
				},
			)
		}
	}

	expect {
		row = |bytes, hex, told| WitnessView.cells([("byte_len", bytes), ("hex_preview", hex), ("shown_text", told)])
		row("34", "52465a01", "R\u(1)") == [{ hex: "52", text: "R" }, { hex: "01", text: "·" }]
			and row("2", "ff41", "").map(|c| c.hex) == ["ff", "41"]
			and row("34", "52465a01", "a\u(1)�").is_empty()
			and row("9", "00ff", "").is_empty()
			and row("3", "4c4554", "LET").map(|c| c.text) == ["L", "E", "T"]
			and row("20", "52465a01", "LET").len() == 3
			and row("99", "52465a01", Str.repeat("\u(1)", 33)).is_empty()
	}

	## The text of the same bytes is above, so a screen reader need not visit
	## every one.
	byte_cells : Signal(ctx, List(WitnessView.Cell)) -> Elem(ctx)
	byte_cells = |list| Engine.when(
		list.map(|xs| !xs.is_empty()),
		|| Html.div(
			"proof-bits refuted",
			[
				Engine.element(
					"div",
					[Engine.attr("aria-hidden", "true")],
					[
						Engine.each(
							list.map(Engine.Rows.by_position),
							|cell| Html.div_attrs(
								[Engine.class_s(cell.item().map(|c| if (c.text == "·") "" else "on"))],
								[Html.span_s(cell.item().map(|c| c.hex), []), Engine.element("small", [], [Engine.text_s(cell.item().map(|c| c.text))])],
							),
						),
					],
				),
				Html.p("Hex above, printable text below.", "check-note"),
			],
		),
		|| Engine.text(""),
	)

	## A text with its control characters written out, as in `escaped`.
	visible : Str -> Str
	visible = |text| Str.from_utf8_lossy(
		text.to_utf8().map(
			|b| if b == '\\' {
				['\\', '\\']
			} else if WitnessView.is_control(b) {
				['\\', 'x', WitnessView.digit(b // 16), WitnessView.digit(b % 16)]
			} else {
				[b]
			},
		).join(),
	)

	shown : Decode.Row -> WitnessView.Shown
	shown = |r| {
		hex = Decode.text(r, "hex_preview")
		pairs = WitnessView.hex_pairs(hex)
		told = Decode.text(r, "shown_text")
		count = Decode.uint(r, "byte_len")
		cut_ = pairs.len() < count
		# The text is that of the saved bytes themselves, not of a value that
		# was made from them.
		start = Str.from_utf8_lossy(
			pairs.take_first(
				if cut_ {
					pairs.len().max(4) - 4
				} else {
					pairs.len()
				},
			).map(WitnessView.byte_of),
		)
		literal = if cut_ {
			!start.is_empty() and told.starts_with(start)
		} else {
			told == start
		}
		size = Fmt.plural(count, "byte", "bytes")
		if pairs.is_empty() and count > 0 {
			{ size, note: "", text: told, bytes: "", hex }
		} else if count == 0 {
			{ size, note: "The input is empty.", text: "", bytes: "", hex }
		} else if literal and WitnessView.is_plain(told) {
			{ size, note: "", text: told, bytes: "", hex }
		} else if literal or told.is_empty() {
			{
				size,
				note: Str.join_with(
					[
						"A byte that cannot be printed is written as \\x and two hex digits.",
						if cut_ {
							"Only the first ${pairs.len().to_str()} bytes are shown. The stored input has all ${Fmt.grouped(count)}."
						} else {
							""
						},
					].drop_if(Str.is_empty),
					" ",
				),
				text: "",
				bytes: WitnessView.escaped(pairs),
				hex,
			}
		} else {
			value = "The text below is the value that the target made from them."
			(control, lost) = (told.to_utf8().any(WitnessView.is_control), told.contains("�"))
			if control or lost {
				# A copy of this text would be another input.
				notes = [
					value,
					if control {
						"A byte that cannot be printed is written as \\x and two hex digits."
					} else {
						""
					},
					if lost {
						"� stands for bytes that are not text."
					} else {
						""
					},
				]
				{ size: "Stored as ${size}", note: Str.join_with(notes.drop_if(Str.is_empty), " "), text: "", bytes: WitnessView.visible(told), hex }
			} else {
				{ size: "Stored as ${size}", note: value, text: told, bytes: "", hex }
			}
		}
	}

	expect {
		row = |bytes, hex, told| [("byte_len", bytes), ("hex_preview", hex), ("shown_text", told)]
		control = WitnessView.shown(row("10", "524f4321010000000000", "ROC!\u(1)\u(0)\u(0)\u(0)\u(0)\u(0)"))
		value = WitnessView.shown(row("20", "52465a01", "LET"))
		control.size == "10 bytes" and control.text.is_empty() and control.bytes == "ROC!\\x01\\x00\\x00\\x00\\x00\\x00"
			and value.size == "Stored as 20 bytes" and value.text == "LET"
			# A value made from the bytes hides nothing either.
			and WitnessView.shown(row("34", "52465a01", "ROC!\u(1)\u(0)\u(1f)é")).bytes == "ROC!\\x01\\x00\\x1fé"
			and WitnessView.shown(row("34", "52465a01", "ROC!\u(1)")).text.is_empty()
			and WitnessView.shown(row("9", "52465a01", "a�")).note.contains("not text")
			and WitnessView.shown(row("3", "4c4554", "LET")) == { size: "3 bytes", note: "", text: "LET", bytes: "", hex: "4c4554" }
			and WitnessView.shown(row("0", "", "")).note == "The input is empty."
			# A break inside a text stays a text. One at the end would be lost.
			and WitnessView.shown(row("3", "610a62", "a\nb")).text == "a\nb"
			and WitnessView.shown(row("2", "610a", "a\n")).bytes == "a\\x0a"
			# Text of more than one byte a character, whole and cut.
			and WitnessView.shown(row("2", "c3a9", "é")).text == "é"
			and WitnessView.shown(row("9", "00414243c3", "")).note.contains("first 5 bytes")
	}

	copy_text : Str, Signal(ctx, Str) -> Elem(ctx)
	copy_text = |label, text| Engine.state(
		{ box: Engine.outbox({}), notice: "" },
		|copied| Html.div(
			"toolbar",
			[
				Html.button(label, [], copied.update_by(text.lift(), |s, t| { box: s.box.post(t), notice: "" })),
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

	render : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), WitnessView.Look -> Elem(ctx)
	render = |data, token, id, how| {
		found = data.map2(id, WitnessView.sent)
		Engine.when(
			id.map(|n| !n.is_empty()),
			|| Engine.remount_on(
				id,
				|| Engine.when(
					found.map(|r| !r.is_empty()),
					|| WitnessView.input(found, token, id, how),
					|| Api.slice(token, id.map(|n| "/api/witness/${n}"), |answer| WitnessView.input(answer.map(|d| Decode.first(d, "witness")), token.lift(), id.lift(), how)),
				),
			),
			|| Engine.text(""),
		)
	}

	input : Signal(ctx, Decode.Row), Signal(ctx, Str), Signal(ctx, Str), WitnessView.Look -> Elem(ctx)
	input = |found, token, id, how| {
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
		look = row.map(WitnessView.shown)
		has_text = look.map(|l| !l.text.is_empty())
		parsed = shown_sig.map(WitnessView.parse_recording)
		is_trace = parsed.map(|p| p.is_trace)
		details = SliceUi.detail("Saved input", row, [ReportTable.column("size_fmt", "Stored size"), ReportTable.column("sha256", "SHA-256"), ReportTable.column("hex_preview", "First 256 bytes in hex")])
		excerpt = Html.div(
			"",
			[
				Engine.when(
					look.map(|l| !(l.text.is_empty() and l.bytes.is_empty())),
					|| Html.pre_s(
						look.map(
							|l| if l.text.is_empty() {
								l.bytes
							} else {
								l.text
							},
						),
						[Engine.class("suite-source suite-witness-text"), Engine.test_id("witness-text")],
					),
					|| Engine.text(""),
				),
			],
		)
		save = WitnessView.download(token, id)
		trace_view = Engine.when(
			is_trace,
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
			|| if how == Rows {
				WitnessView.figures(look)
			} else Html.div(
				"",
				[
					Engine.element(
						"p",
						[Engine.class("check-note"), Engine.test_id("witness-size")],
						[Engine.element("strong", [], [Engine.text_s(look.map(|l| l.size))]), Engine.text_s(look.map(|l| if (l.note.is_empty()) "" else ". ${l.note}"))],
					),
					excerpt,
				],
			),
		)
		copies = Html.div(
			"toolbar suite-witness-tools",
			[
				Engine.when(has_text, || WitnessView.copy_text("Copy text", look.map(|l| l.text)), || Engine.text("")),
				Engine.when(
					row.map2(look, |r, l| !l.hex.is_empty() and l.hex.count_utf8_bytes() == Decode.uint(r, "byte_len") * 2),
					|| WitnessView.copy_text("Copy stored hex", look.map(|l| l.hex)),
					|| Engine.text(""),
				),
				save,
			],
		)
		# Two inputs of one text differ in their bytes, so the hash stays near.
		bytes_block = Engine.element(
			"details",
			[],
			[
				Engine.element("summary", [], [Engine.text("Size, hash and hex")]),
				details,
			],
		)
		if how == Rows {
			Html.div(
				"suite-witness-preview",
				[
					trace_view,
					Engine.element("details", [], [Engine.element("summary", [], [Engine.text("Copy or save the input")]), copies, details]),
				],
			)
		} else if how != Whole {
			Html.div("suite-witness-preview", [trace_view, copies, bytes_block])
		} else {
			Html.div("suite-panel suite-witness-preview", [trace_view, copies, bytes_block])
		}
	}

	figures : Signal(ctx, WitnessView.Shown) -> Elem(ctx)
	figures = |look| Html.div(
		"",
		[
			Engine.element(
				"dl",
				[Engine.class("check-facts")],
				[
					Html.div(
						"",
						[
							Engine.element("dt", [], [Engine.text("Input")]),
							Engine.element("dd", [Engine.class("mono"), Engine.test_id("witness-text")], [Engine.text_s(look.map(|l| if (l.text.is_empty()) l.bytes else l.text))]),
						],
					),
					Html.div(
						"",
						[
							Engine.element("dt", [], [Engine.text("Stored size")]),
							Engine.element("dd", [Engine.test_id("witness-size")], [Engine.text_s(look.map(|l| l.size.drop_prefix("Stored as ")))]),
						],
					),
				],
			),
			# The bytes are drawn above, so only how the text writes them is new.
			Html.p_s(look.map(|l| if (l.bytes.is_empty()) "" else "A byte that cannot be printed is written as \\x and two hex digits."), [Engine.class("check-note")]),
		],
	)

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
									"Save the stored input",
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
										"Download the stored input"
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
