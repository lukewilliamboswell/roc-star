import pf.Engine exposing [Elem, Signal]
import pf.Html
import pf.Clipboard
import Decode
import Fmt
import Outcome
import Route
import SuiteLenses

## The one layout of a check. Every page answers the same questions in the
## same order: what was the result, what is the evidence, what can I do next,
## what was not checked. Search settings and solver figures come after that,
## under Details.
CheckPage := [].{

	## Which recorded thing a command acts on, as in the `commands` section.
	Subject : { kind : Str, id : Str }

	Detail(ctx) : { id : Str, label : Str, hidden : Signal(ctx, Bool), body : (() -> Elem(ctx)) }

	Body(ctx, st) : {
		data : Signal(ctx, Decode.Slice),
		row : Signal(ctx, Decode.Row),
		token : Signal(ctx, Str),

		## The heading that says what the evidence is, and what follows `figure`.
		evidence_title : Signal(ctx, Str),
		evidence : List(Elem(ctx)),

		## The picture of the evidence, on a surface of its own directly below the
		## result, and its size or scale in a word or two. Without one the heading
		## is there for a screen reader only.
		has_figure : Signal(ctx, Bool),
		caption : Signal(ctx, Str),
		figure : List(Elem(ctx)),

		## Whose commands to offer. The commands of the whole target always follow.
		subjects : Signal(ctx, List(CheckPage.Subject)),

		## What to do before running anything, or empty.
		advice : Signal(ctx, Str),

		## Anything to do next besides running a command.
		next : List(Elem(ctx)),
		details : List(CheckPage.Detail(ctx)),

		kept : CheckPage.Kept(st),
	}

	## What outlives a check: the selected detail tab, whose id is part of the
	## address, the shell the reader chose for commands, and the address of
	## the check to load ahead.
	Kept(st) : { tab : Engine.Cell(st, Str), shell : Engine.Cell(st, Str), ahead : Engine.Cell(st, Str) }

	## A part with state of its own, such as the place in a long table or a
	## note that something was copied. The view stays from one check to the
	## next of the same kind, and this part starts again.
	fresh : Signal(ctx, Decode.Slice), (() -> Elem(ctx)) -> Elem(ctx)
	fresh = |data, part| Engine.remount_on(data.map(Decode.subject), part)

	## Use as `CheckPage.body({ .. })` below `CheckPage.header`.
	body : CheckPage.Body(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	body = |props| {
		gaps = props.data.map2(props.row, CheckPage.gaps_of)
		commands = props.data.map2(props.subjects, CheckPage.commands_for)
		notes = props.data.map(|d| Decode.rows(d, "notes").keep_if(|n| !Decode.text(n, "target_id").is_empty() and (!Outcome.is_gap(n) or Decode.text(n, "code").starts_with("max_growth_")) and !["trace_target", "empty_mutant_inventory"].contains(Decode.text(n, "code"))))
		details = props.details.append({
			id: "notes",
			label: "Notes",
			hidden: notes.map(|ns| ns.is_empty()),
			body: || Engine.element(
				"ul",
				[Engine.class("check-list")],
				[
					Engine.each(notes.map(|xs| Engine.Rows.distinct(xs, |n| Decode.text(n, "note_id"))), |n| Engine.element("li", [], [Engine.text_s(n.field(|v| Outcome.stop(Decode.text(v, "message"))))])),
				],
			),
		})
		Html.div(
			"check-page",
			[
				Engine.element(
					"section",
					[Engine.class("check-section"), Engine.test_id("check-evidence"), Engine.ref("check-evidence"), Engine.attr("tabindex", "-1"), Engine.attr_s("aria-label", props.evidence_title)],
					[
						Engine.when(
							props.has_figure,
							|| Html.div(
								"check-figure",
								[
									Html.div(
										"check-figure-head",
										[
											Engine.element("h2", [], [Engine.text_s(props.evidence_title)]),
											Html.span_s(props.caption, [Engine.class("check-caption"), Engine.test_id("check-caption")]),
										],
									),
									Html.div("check-evidence", props.figure),
								],
							),
							|| Engine.element("h2", [Engine.class("visually-hidden")], [Engine.text_s(props.evidence_title)]),
						),
						Html.div("check-evidence", props.evidence),
					],
				),
				Engine.element(
					"section",
					[Engine.class("check-section"), Engine.test_id("check-next"), Engine.ref("check-next"), Engine.attr("tabindex", "-1"), Engine.attr("aria-label", "What to do next")],
					[
						Html.h2("What to do next", ""),
						Engine.when(props.advice.map(|text| !text.is_empty()), || Engine.element("p", [Engine.class("check-advice"), Engine.test_id("check-advice")], [CheckPage.rich(props.advice)]), || Engine.text("")),
						CheckPage.fresh(props.data, || CheckPage.command_list(commands, props.kept.shell, "Commands")),
						CheckPage.fresh(props.data, || Html.div("check-next-more", props.next)),
						CheckPage.peer_list(props.data.map(|d| CheckPage.peers_of(d).linked), "Related targets", props.token, props.kept.ahead),
						CheckPage.peer_list(props.data.map(|d| CheckPage.peers_of(d).named), "", props.token, props.kept.ahead),
					],
				),
				Engine.when(
					gaps.map(|xs| !xs.is_empty()),
					|| Engine.element(
						"section",
						[Engine.class("check-section"), Engine.test_id("check-unchecked")],
						[
							Html.h2("What was not checked", ""),
							CheckPage.gap_list(gaps),
						],
					),
					|| Engine.text(""),
				),
				CheckPage.detail_section(props.data, details, props.kept.tab),
				CheckPage.fresh(
					props.data,
					|| Engine.element(
						"details",
						[Engine.class("check-share"), Engine.test_id("check-share")],
						[
							Engine.element("summary", [], [Engine.text("Summary for a bug report")]),
							CheckPage.snippet({
								id: "summary",
								title: "What the summary holds",
								copy: "Copy report summary",
								note: Engine.const("It leaves out the access token, the saved input and the source code. Look for private details in the names and notes before you share it."),
								text: props.data.map2(props.row, CheckPage.summary),
							}),
						],
					),
				),
			],
		)
	}

	## The name, the result as one badge and one sentence. Every kind of check
	## uses it, so the overview and the page never disagree.
	## `inside` is for a target beside the list, where the headline of the suite
	## is the first heading.
	header : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Bool) -> Elem(ctx)
	header = |data, row, inside| {
		reading = data.map2(row, Outcome.target)
		limit = data.map2(row, Outcome.limit_beside_failure)
		Engine.element(
			"header",
			# The arrows keep the focus, so say what they led to.
			[Engine.class("check-header"), Engine.attr("aria-live", "polite")],
			[
				Html.div("check-result", [CheckPage.badge(reading), Html.span_s(data.map2(row, CheckPage.kind_line), [Engine.class("suite-kind")])]),
				Engine.element(
					"h1",
					[
						Engine.test_id("suite-target-title"),
						Engine.attr_presence(
							"aria-level",
							inside.map(
								|yes| if yes {
									Present("2")
								} else {
									Absent
								},
							),
						),
					],
					[Engine.text_s(row.map(|r| Decode.text(r, "name")))],
				),
				Engine.element("p", [Engine.class("check-sentence"), Engine.test_id("check-sentence")], [CheckPage.rich(reading.map(|r| r.sentence))]),
				Engine.state(
					0.U64,
					|jumps| Html.div(
						"narrow-only",
						[
							Html.button("What to do next", [Engine.class("suite-quiet check-jump")], jumps.update(|n| n + 1)),
							Engine.watch_changes(jumps.signal(), |n| if (n == 0) [] else [Engine.command(FocusInPlace("check-next")), Engine.command(Engine.scroll_into_view("check-next", { block: Start, behavior: Instant }))], Engine.ignore({})),
						],
					),
				),
				Engine.when(limit.map(|text| !text.is_empty()), || Engine.element("p", [Engine.class("check-limit"), Engine.test_id("check-limit")], [CheckPage.rich(limit)]), || Engine.text("")),
			],
		)
	}

	badge : Signal(ctx, Outcome.Reading) -> Elem(ctx)
	badge = |reading| Html.span_s(
		reading.map(|r| r.badge),
		[
			Engine.class_s(reading.map(|r| "suite-badge ${Outcome.tone_class(r.tone)} ${Outcome.sign(r.is)}")),
			Engine.test_id("check-badge"),
		],
	)

	kind_line : Decode.Slice, Decode.Row -> Str
	kind_line = |data, r| {
		module_ = Decode.text(r, "module_hint")
		time = match Decode.number(r, "duration_ms") {
			Ok(ms) => "took ${CheckPage.duration(ms)}"
			Err(_) => ""
		}
		Str.join_with(
			[
				Outcome.kind_name(Outcome.kind_of(data, r)),
				if module_.is_empty() {
					""
				} else {
					"module ${module_}"
				},
				time,
			].drop_if(Str.is_empty),
			" · ",
		)
	}

	duration : F64 -> Str
	duration = |ms| if ms < 1 {
		"under 1 ms"
	} else if ms < 1000 {
		"${Fmt.fixed(ms, 0)} ms"
	} else if ms < 60000 {
		"${Fmt.fixed(ms / 1000, 1)} s"
	} else {
		"${Fmt.fixed(ms / 60000, 1)} min"
	}

	## What was not checked, without what the top of the page has said. The
	## whole diagnostic of a growth limit is under Details.
	gaps_of : Decode.Slice, Decode.Row -> List(Str)
	gaps_of = |data, row| {
		id = Decode.text(row, "target_id")
		top = "${Outcome.target(data, row).sentence} ${Outcome.limit_beside_failure(data, row)}"
		growth = Decode.rows(data, "notes").keep_if(|n| Decode.text(n, "target_id") == id and Decode.text(n, "code").starts_with("max_growth_")).map(|n| Outcome.note_limit(n).text)
		# The badge and the sentence say that all of it was left out.
		if Outcome.status_of(data, row) == "nothing_to_check" {
			return []
		}
		Outcome.limits(data, row).drop_if(|l| (!l.says.is_empty() and top.contains(l.says)) or growth.contains(l.text)).map(|l| l.text)
	}

	gap_list : Signal(ctx, List(Str)) -> Elem(ctx)
	gap_list = |gaps| Engine.element(
		"ul",
		[Engine.class("check-list")],
		[
			Engine.each(gaps.map(|xs| Engine.Rows.by_position(xs)), |gap| Engine.element("li", [], [CheckPage.rich(gap.item())])),
		],
	)

	## Sentences mark a name from the user's code with backticks.
	parts : Str -> List({ text : Str, look : Str })
	parts = |text| {
		pieces = text.split_on("`")
		if pieces.len() % 2 == 0 {
			return CheckPage.flags(text)
		}
		pieces.map_with_index(|piece, i| (piece, i % 2 == 1)).fold(
			[],
			|out, (piece, code)| if piece.is_empty() {
				out
			} else if code {
				out.append({
					text: piece,
					look: if piece.starts_with("--") {
						"suite-code suite-flag"
					} else {
						"suite-code"
					},
				})
			} else {
				out.concat(CheckPage.flags(piece))
			},
		)
	}

	## An option such as `--fuzz` stays on one line: a browser breaks after `--`.
	flags : Str -> List({ text : Str, look : Str })
	flags = |text| {
		joined = text.split_on(" ").map_with_index(|word, i| if (i == 0) word else " ${word}")
		joined.fold(
			[],
			|out, word| if word.trim().starts_with("--") {
				lead = if (word.starts_with(" ")) [{ text: " ", look: "" }] else []
				out.concat(lead).append({ text: word.trim(), look: "suite-flag" })
			} else {
				match out.last() {
					Ok(before) if before.look.is_empty() => out.drop_last(1).append({ text: before.text.concat(word), look: "" })
					_ => out.append({ text: word, look: "" })
				}
			},
		)
	}

	rich : Signal(ctx, Str) -> Elem(ctx)
	rich = |text| Engine.each(
		text.map(|t| Engine.Rows.by_position(CheckPage.parts(t))),
		|entry|
			Html.span_s(
				entry.item().map(|p| p.text),
				[
					Engine.class_s(
						entry.item().map(
							|p| p.look,
						),
					),
				],
			),
	)

	expect CheckPage.parts("Rule `a b` is broken.") == [{ text: "Rule ", look: "" }, { text: "a b", look: "suite-code" }, { text: " is broken.", look: "" }]
	expect CheckPage.parts("`--fuzz`") == [{ text: "--fuzz", look: "suite-code suite-flag" }]
	expect CheckPage.parts("an odd ` mark") == [{ text: "an odd ` mark", look: "" }]
	expect CheckPage.parts("a --fuzz build") == [{ text: "a", look: "" }, { text: " ", look: "" }, { text: "--fuzz", look: "suite-flag" }, { text: " build", look: "" }]

	detail_section : Signal(ctx, Decode.Slice), List(CheckPage.Detail(ctx)), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	detail_section = |data, details, tab| {
		visible = details.fold(
			Engine.const([]),
			|acc, d| acc.map2(
				d.hidden,
				|ids, hidden| if hidden {
					ids
				} else {
					ids.append(d.id)
				},
			),
		)
		current = visible.map2(
			tab.signal(),
			|ids, id| if ids.contains(id) {
				id
			} else {
				ids.first() ?? ""
			},
		)
		Engine.when(
			visible.map(|ids| !ids.is_empty()),
			|| Engine.element(
				"section",
				[Engine.class("check-section check-details"), Engine.test_id("check-details")],
				[
					Html.h2("Details", ""),
					Engine.when(
						visible.map(|ids| ids.len() < 2),
						|| Engine.element("h3", [], [Engine.text_s(visible.map(|ids| details.find_first(|d| ids.contains(d.id)).map_ok(|d| d.label) ?? ""))]),
						|| SuiteLenses.strip({
							label: "Details",
							group: "details",
							of: data.map(Decode.subject),
							tabs: details.map(|d| { id: d.id, label: d.label, hidden: d.hidden }),
							current,
							click: |id| Engine.handle(|_| [tab.set(id)]),
							key: Engine.handle_by({ current, visible }.Engine.Signal.map(|v| v), |v, press| [tab.set(SuiteLenses.beside(v.visible, v.current, press.heard == SuiteLenses.right))]),
						}),
					),
					Engine.element(
						"div",
						[
							Engine.class("check-detail"),
							Engine.attr("id", SuiteLenses.panel_id("details")),
							# A text alone has nothing that takes the focus.
							Engine.attr_presence("tabindex", visible.map(|ids| if (ids.len() < 2) Absent else Present("0"))),
							Engine.attr_presence("aria-labelledby", visible.map2(current, |ids, id| if (ids.len() < 2) Absent else Present(SuiteLenses.tab_id("details", id)))),
							Engine.attr_presence(
								"role",
								visible.map(
									|ids| if ids.len() < 2 {
										Absent
									} else {
										Present("tabpanel")
									},
								),
							),
						],
						[
							Engine.switch(
								current,
								details.map(|d| d.id).append(""),
								|id| match details.find_first(|d| d.id == id) {
									Ok(d) => CheckPage.fresh(data, d.body)
									Err(_) => Engine.text("")
								},
							),
						],
					),
				],
			),
			|| Engine.text(""),
		)
	}

	## Another target to go on to: one that the recording links to this one, or
	## one of the same name. A name alone says nothing about what the two share.
	Peer : { route : Str, id : U64, title : Str, name : Str, note : Str, badge : Str, look : Str }

	peers_of : Decode.Slice -> { linked : List(CheckPage.Peer), named : List(CheckPage.Peer) }
	peers_of = |data| {
		own = Decode.text(Decode.first(data, "target"), "name")
		known = Decode.rows(data, "peers")
		links = Decode.related_links(data)
		id_of = |row| Decode.uint(row, "target_id")
		title = |id, kind| "${Outcome.numbered([("target_id", id.to_str())])} · ${kind}"
		looks = |reading| "suite-badge ${Outcome.tone_class(reading.tone)} ${Outcome.sign(reading.is)}"
		{
			linked: links.map(
				|l| match known.find_first(|row| id_of(row) == l.peer_target_id) {
					Ok(row) => {
						reading = Outcome.target(data, row)
						{ route: l.peer_kind, id: l.peer_target_id, title: title(l.peer_target_id, Outcome.kind_name(Outcome.kind_of(data, row))), name: l.peer_name, note: CheckPage.link_words({ ..l, peer_status: "" }), badge: reading.badge, look: looks(reading) }
					}
					Err(_) => { route: l.peer_kind, id: l.peer_target_id, title: title(l.peer_target_id, Outcome.kind_name(l.peer_kind)), name: l.peer_name, note: CheckPage.link_words(l), badge: "", look: "" }
				},
			),
			named: known.keep_if(|row| Decode.text(row, "name") == own and !links.any(|l| l.peer_target_id == id_of(row))).map(
				|row| {
					reading = Outcome.target(data, row)
					{ route: Decode.text(row, "kind"), id: id_of(row), title: "${title(id_of(row), Outcome.kind_name(Outcome.kind_of(data, row)))} · same name", name: "", note: "", badge: reading.badge, look: looks(reading) }
				},
			),
		}
	}

	expect {
		target = |id, kind, name, status| [("target_id", id), ("kind", kind), ("name", name), ("status", status)]
		link = [("link_kind", "fuzz_to_profile"), ("direction", "outgoing"), ("peer_target_id", "9"), ("peer_name", "a"), ("peer_kind", "profile"), ("peer_status", "error")]
		page = |peers| CheckPage.peers_of([("target", [target("1", "fuzz", "a", "finding")]), ("related_links", [link]), ("peers", peers)])
		found = page([target("9", "profile", "a", "error"), target("12", "bench_workload", "a", "finding"), target("13", "solve", "b", "finding")])
		found.linked.map(|p| (p.title, p.name, p.note, p.badge)) == [("Target 09 · Profile", "a", "profile of this target's inputs", "Stopped early")]
			# A shared name is offered as that, and not as a relation.
			and found.named.map(|p| (p.title, p.note, p.badge)) == [("Target 12 · Benchmark · same name", "", "Failed")]
			and page([]).linked.map(|p| p.note) == ["profile of this target's inputs, stopped early"]
	}

	peer_link : Signal(ctx, CheckPage.Peer), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	peer_link = |peer, token, ahead| {
		href = peer.map2(token, |p, key| Route.link(Route.target(p.route, p.id), key))
		Engine.element(
			"a",
			[Engine.attr_s("href", href), Engine.on("pointerenter", Engine.handle_by(href, |to, _| [ahead.set(to)]))],
			[Engine.text_s(peer.map(|p| if (p.name.is_empty()) p.title else "${p.title} · ${p.name}"))],
		)
	}

	## The related targets that failed, for the top of the evidence.
	failing : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	failing = |data, token, ahead| Engine.each(
		data.map(
			|d| {
				peers = CheckPage.peers_of(d).linked
				failed = Decode.related_links(d).keep_if(|l| ["finding", "error"].contains(l.peer_status))
				rows = failed.map(|link| { link, peer: peers.find_first(|p| p.id == link.peer_target_id) ?? { route: link.peer_kind, id: link.peer_target_id, title: "", name: link.peer_name, note: "", badge: "", look: "" } })
				Engine.Rows.distinct(rows, |r| "${r.link.link_kind}:${r.peer.id.to_str()}")
			},
		),
		|entry| {
			link = entry.item().map(|r| r.link)
			Engine.element(
				"p",
				[Engine.class("check-note"), Engine.test_id("check-failing")],
				[
					Engine.text_s(link.map(|l| if (l.peer_status == "finding") "A related target failed: " else "A related target stopped early: ")),
					CheckPage.peer_link(entry.item().map(|r| r.peer), token.lift_row(), ahead),
					Engine.text_s(link.map(|l| ", the ${CheckPage.link_role(l)}.")),
				],
			)
		},
	)

	peer_list : Signal(ctx, List(CheckPage.Peer)), Str, Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	peer_list = |peers, heading, token, ahead| Engine.when(
		peers.map(|xs| !xs.is_empty()),
		|| Html.div(
			"check-related",
			[
				if heading.is_empty() {
					Engine.text("")
				} else {
					Html.h3(heading, "")
				},
				Engine.element(
					"ul",
					[Engine.class("check-peers")],
					[
						Engine.each(
							peers.map(Engine.Rows.by_position),
							|entry| Engine.element(
								"li",
								[Engine.test_id("check-peer")],
								[
									CheckPage.peer_link(entry.item(), token.lift_row(), ahead),
									Html.span_s(entry.item().map(|p| p.note), [Engine.class("muted")]),
									Html.span_s(entry.item().map(|p| p.badge), [Engine.class_s(entry.item().map(|p| p.look))]),
								],
							),
						),
					],
				),
			],
		),
		|| Engine.text(""),
	)

	## What the other end of a link is to this target.
	link_role : Decode.RelatedLink -> Str
	link_role = |l| match l.link_kind {
		"solve_to_fuzz" => if l.direction == "outgoing" {
			"fuzz target that also tries the solver's examples"
		} else {
			"proof whose examples this target tries"
		}
		"model_to_fuzz" => if l.direction == "outgoing" {
			"fuzz target that follows the same model"
		} else {
			"model this target follows"
		}
		"mutants_to_spec" => if l.direction == "incoming" {
			"tests this target with deliberate faults"
		} else {
			"target these mutants test"
		}
		"symbolic_to_model" => if l.direction == "incoming" {
			"proof about the same model"
		} else {
			"model this proof is about"
		}
		"fuzz_to_profile" => if l.direction == "outgoing" {
			"profile of this target's inputs"
		} else {
			"fuzz target the inputs come from"
		}
		"fuzz_to_bench" => if l.direction == "outgoing" {
			"benchmark of this target's inputs"
		} else {
			"fuzz target the inputs come from"
		}
		_ => Outcome.kind_name(l.peer_kind)
	}

	link_words : Decode.RelatedLink -> Str
	link_words = |l| {
		what = CheckPage.link_role(l)
		state = match l.peer_status {
			"finding" => ", failed"
			"error" => ", stopped early"
			"inconclusive" => ", inconclusive"
			"nothing_to_check" => ", had nothing to check"
			_ => ""
		}
		score = match l.peer_mutation_score_pct {
			Ok(pct) => ", ${Fmt.fixed(pct, 0)}% caught"
			Err(_) => ""
		}
		note = l.note.replace_first("1 witness", "1 shared input").replace_first(" witnesses", " shared inputs")
		more = if note.ends_with(" shared input") or note.ends_with(" shared inputs") {
			", ${note}"
		} else {
			""
		}
		"${what}${more}${state}${score}"
	}

	# ------------------------------------------------------------ commands

	commands_for : Decode.Slice, List(CheckPage.Subject) -> List(Decode.Row)
	commands_for = |data, subjects| {
		rows = Decode.rows(data, "commands")
		of = |subject| rows.keep_if(|r| Decode.text(r, "subject_kind") == subject.kind and Decode.text(r, "subject_id") == subject.id)
		chosen = subjects.map(of).join()
		all = chosen.concat(rows.keep_if(|r| Decode.text(r, "subject_kind") == "target"))
		# A command that only prints comes after those that run the check.
		shows = |r| Decode.text(r, "action") == "show"
		all.drop_if(shows).concat(all.keep_if(shows))
	}

	shells : List(Decode.Row) -> List(Str)
	shells = |rows| ["powershell", "sh"].keep_if(|shell| rows.any(|r| Decode.text(r, "shell") == shell))

	shell_name : Str -> Str
	shell_name = |shell| match shell {
		"powershell" => "PowerShell"
		"sh" => "Bash"
		_ => shell
	}

	## The commands the server sent, ready to run as they are. Nothing on this
	## side builds or edits command text.
	command_list : Signal(ctx, List(Decode.Row)), Engine.Cell(st, Str), Str -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	command_list = |rows, wanted, title| Engine.state(
		{ box: Engine.outbox({}), copied: "", blocked: False },
		|state| {
			all = rows.lift()
			held = state.signal()
			offered = all.map(CheckPage.shells)
			shell = offered.map2(
				wanted.signal(),
				|names, name| if names.contains(name) {
					name
				} else {
					names.first() ?? ""
				},
			)
			shown = all.map2(shell, |rs, name| rs.keep_if(|r| Decode.text(r, "shell") == name))
			Html.div(
				"check-commands",
				[
					Engine.on_post(
						held.map(|s| s.box),
						|(_, text)| [Clipboard.text(text)],
						state.on_result(
							|s, (id, _), result| if result.is_ok() {
								{ ..s, copied: id, blocked: False }
							} else {
								{ ..s, copied: "", blocked: True }
							},
						),
					),
					Engine.when(
						offered.map(|names| names.len() > 1),
						|| Html.div_attrs(
							[Engine.class("bench-segment check-shell"), Engine.attr("role", "group"), Html.aria_label("Shell for the commands")],
							["powershell", "sh"].map(
								|name|
									Html.button(
										CheckPage.shell_name(name),
										[
											Engine.class_s(
												shell.map(
													|s| if s == name {
														"active"
													} else {
														""
													},
												),
											),
											Engine.attr_s(
												"aria-pressed",
												shell.map(
													|s| if s == name {
														"true"
													} else {
														"false"
													},
												),
											),
										],
										Engine.handle(|_| [wanted.set(name)]),
									),
							),
						),
						|| Engine.text(""),
					),
					CheckPage.command_rows(title, shown.map(|rs| rs.take_first(1)), state),
					Engine.when(
						shown.map(|rs| rs.len() > 1),
						|| Engine.element(
							"details",
							[Engine.class("check-more-commands")],
							[
								Engine.element("summary", [], [Engine.text_s(shown.map(|rs| "Other commands (${(rs.len() - 1).to_str()})"))]),
								CheckPage.command_rows("Other commands", shown.map(|rs| rs.drop_first(1)), state),
							],
						),
						|| Engine.text(""),
					),
					Engine.when(all.map(|rs| rs.is_empty()), || Html.p("This recording has no command for this target.", "muted"), || Engine.text("")),
					Html.p_s(
						held.map(
							|s| if s.blocked {
								"The browser blocked the copy. Select the text to copy it."
							} else if s.copied.is_empty() {
								""
							} else {
								"Copied."
							},
						),
						[Engine.class("muted"), Engine.attr("role", "status")],
					),
				],
			)
		},
	)

	Copying : { box : Engine.Outbox((Str, Str)), copied : Str, blocked : Bool }

	command_rows : Str, Signal(ctx, List(Decode.Row)), Engine.State(ctx, CheckPage.Copying) -> Elem(ctx)
	command_rows = |title, rows, state_| {
		state = state_
		held = state.signal()
		Engine.element(
			"ul",
			[Html.aria_label(title)],
			[
				Engine.each(
					rows.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "command_id"))),
					|entry| {
						r = entry.item()
						Engine.element(
							"li",
							[Engine.class("check-command-row")],
							[
								Html.span_s(r.map(|c| Decode.text(c, "label")), []),
								Engine.element("pre", [Engine.class("suite-source check-command-text")], [CheckPage.wrapped(r.map(|c| Decode.text(c, "text")))]),
								Html.button_s(
									r.map2(
										held.lift_row(),
										|c, s| if s.copied == Decode.text(c, "command_id") {
											"Copied"
										} else {
											"Copy"
										},
									),
									[
										Engine.test_id("check-copy-command"),
										Engine.attr_s(
											"aria-label",
											r.map2(
												held.lift_row(),
												|c, s| if s.copied == Decode.text(c, "command_id") {
													"Copied: ${Decode.text(c, "label")}"
												} else {
													"Copy command: ${Decode.text(c, "label")}"
												},
											),
										),
									],
									state.lift_row().update_by(r, |s, c| { ..s, box: s.box.post((Decode.text(c, "command_id"), Decode.text(c, "text"))), copied: "" }),
								),
							],
						)
					},
				),
			],
		)
	}

	## A command with each option name in one piece: a browser breaks a line
	## after a hyphen. The text itself is as the server sent it.
	command_parts : Str -> List({ text : Str, look : Str })
	command_parts = |text| {
		pieces = text.split_on("--")
		first = pieces.first() ?? ""
		pieces.drop_first(1).fold(
			[{ text: first, look: "" }],
			|out, piece| {
				bytes = piece.to_utf8()
				size = bytes.find_first_index(|b| !((b >= 'a' and b <= 'z') or b == '-')) ?? bytes.len()
				out.append({ text: "--${Str.from_utf8_lossy(bytes.take_first(size))}", look: "suite-option" }).append({ text: Str.from_utf8_lossy(bytes.drop_first(size)), look: "" })
			},
		).drop_if(|p| p.text.is_empty())
	}

	expect CheckPage.command_parts("& 'C:\\é\\c.exe' suite '--target=a' --only=fuzz") == [{ text: "& 'C:\\é\\c.exe' suite '", look: "" }, { text: "--target", look: "suite-option" }, { text: "=a' ", look: "" }, { text: "--only", look: "suite-option" }, { text: "=fuzz", look: "" }]

	wrapped : Signal(ctx, Str) -> Elem(ctx)
	wrapped = |text| Engine.each(text.map(|t| Engine.Rows.by_position(CheckPage.command_parts(t))), |part| Html.span_s(part.item().map(|p| p.text), [Engine.class_s(part.item().map(|p| p.look))]))

	## Text to paste into a Roc file. `text` must compile once the reader has
	## filled in the one name that `note` tells them about.
	snippet : { id : Str, title : Str, copy : Str, note : Signal(ctx, Str), text : Signal(ctx, Str) } -> Elem(ctx)
	snippet = |props| Engine.when(
		props.text.map(|t| !t.is_empty()),
		|| Engine.state(
			{ box: Engine.outbox({}), notice: "" },
			|state| {
				text = props.text.lift()
				Html.div(
					"",
					[
						Engine.on_post(
							state.signal().map(|s| s.box),
							|t| [Clipboard.text(t)],
							state.on_result(
								|s, _, result| {
									..s,
									notice: if result.is_ok() {
										"Copied."
									} else {
										"The browser blocked the copy. Select the text to copy it."
									},
								},
							),
						),
						Html.h3(props.title, ""),
						Engine.element("p", [Engine.class("check-note")], [CheckPage.rich(props.note.lift())]),
						Html.div(
							"check-command-head",
							[
								Html.button(props.copy, [Engine.class("small"), Engine.test_id("check-copy-${props.id}"), Html.aria_label("${props.copy}: ${props.title}")], state.update_by(text, |s, t| { box: s.box.post(t), notice: "" })),
							],
						),
						Html.pre_s(text, [Engine.class("suite-source check-command-text"), Engine.test_id("check-${props.id}")]),
						Html.p_s(state.signal().map(|s| s.notice), [Engine.class("muted"), Engine.attr("role", "status")]),
					],
				)
			},
		),
		|| Engine.text(""),
	)

	## What a bug report needs, without what a reader may not want to send. A
	## limit that could hold a path is left out.
	summary : Decode.Slice, Decode.Row -> Str
	summary = |data, row| {
		meta = Decode.first(data, "run_meta")
		link = Route.link(Route.target(Decode.text(row, "kind"), Decode.uint(row, "target_id")), "")
		line = |label, text| if text.is_empty() {
			[]
		} else {
			["${label}: ${text}"]
		}
		gaps = Outcome.limits(data, row).map(|l| l.text).drop_if(|text| text.contains("/") or text.contains("\\"))
		Str.join_with(
			[
				line("Target", Decode.text(row, "name")),
				line("Kind", Outcome.kind_name(Outcome.kind_of(data, row))),
				line("Result", Outcome.target(data, row).badge),
				line("Page", (link.split_first("?").map_ok(|p| p.before)) ?? link),
				line("roc-star", Decode.text(meta, "platform_release")),
				line("Revision", Decode.text(meta, "git_rev")),
				line("System", Str.join_with([Decode.text(meta, "os"), Decode.text(meta, "arch")].drop_if(Str.is_empty), " ")),
				if gaps.is_empty() {
					[]
				} else {
					["Not checked:"].concat(gaps.map(|gap| "- ${gap}"))
				},
			].join(),
			"\n",
		)
	}

	expect {
		data = [
			("run_meta", [[("status", "ok"), ("os", "windows"), ("command", "C:\\me\\check.exe suite"), ("executable", "C:\\me\\check.exe")]]),
			("notes", [[("note_id", "1"), ("target_id", "2"), ("severity", "caveat"), ("code", "stacks_incomplete"), ("message", "Read C:\\me\\secret.roc")]]),
			("findings", [[("target_id", "2"), ("message", "bad input 77"), ("finding_kind", "roc_crash")]]),
		]
		text = CheckPage.summary(data, [("target_id", "2"), ("name", "parser"), ("kind", "fuzz"), ("status", "finding")])
		text.starts_with("Target: parser\nKind: ") and text.contains("Result: Failed\nPage: ") and !text.contains("me\\") and !text.contains("token") and !text.contains("77")
	}

	## A short row of figures with plain labels.
	facts : Signal(ctx, List((Str, Str))) -> Elem(ctx)
	facts = |items| Engine.when(
		items.map(|xs| !xs.is_empty()),
		|| Engine.element(
			"dl",
			[Engine.class("check-facts")],
			[
				Engine.each(
					items.map(|xs| Engine.Rows.distinct(xs, |(label, _)| label)),
					|entry| Html.div(
						"",
						[
							Engine.element("dt", [], [Engine.text_s(entry.field(|(label, _)| label))]),
							Engine.element("dd", [], [Engine.text_s(entry.field(|(_, value)| value))]),
						],
					),
				),
			],
		),
		|| Engine.text(""),
	)

	## Roc text for a recorded name, or Err when the text stands for something
	## that cannot be written as Roc, such as a function or an opaque value.
	roc_value : Str -> Try(Str, [NotRoc])
	roc_value = |raw| {
		text = raw.trim()
		scan = text.to_utf8().fold(
			{ quoted: False, escaped: False, bad: False },
			|s, b| if s.escaped {
				{ ..s, escaped: False }
			} else if s.quoted {
				if b == '\\' {
					{ ..s, escaped: True }
				} else if b == '"' {
					{ ..s, quoted: False }
				} else {
					s
				}
			} else if b == '"' {
				{ ..s, quoted: True }
			} else if ['<', '>', '#', '\n', '\r', '`'].contains(b) {
				{ ..s, bad: True }
			} else {
				s
			},
		)
		if text.is_empty() or scan.bad or scan.quoted or text.contains("…") or text.contains("...") {
			Err(NotRoc)
		} else {
			Ok(text)
		}
	}

	## An event as Roc. Only a tag, with or without arguments, is sure to be one:
	## a model may show its events in words of its own.
	roc_tag : Str -> Try(Str, [NotRoc])
	roc_tag = |raw| {
		text = CheckPage.roc_value(raw)?
		name = (text.split_first("(").map_ok(|p| p.before)) ?? text
		bytes = name.to_utf8()
		upper = match bytes.first() {
			Ok(b) => b >= 'A' and b <= 'Z'
			Err(_) => False
		}
		plain = bytes.all(|b| (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '_')
		if upper and plain and (name == text or text.ends_with(")")) {
			Ok(text)
		} else {
			Err(NotRoc)
		}
	}

	expect ["Enter", "Add(2)", "Arrive(\"bo\")"].all(|text| CheckPage.roc_tag(text) == Ok(text))
	expect ["enter", "Worker 1 enters", "Add(2) then", "Add(<fn>)", "\"Enter\""].all(|text| CheckPage.roc_tag(text) == Err(NotRoc))

	expect CheckPage.roc_value("Arrive(\"bo \\\"b\\\" <3\")") == Ok("Arrive(\"bo \\\"b\\\" <3\")")
	expect ["", "<opaque>", "Add(<function>)", "Say(\"cut", "Long(..."].all(|text| CheckPage.roc_value(text) == Err(NotRoc))

	## A page offers the commands of its own finding, then those of the target.
	expect {
		command = |id, kind, subject, shell| [("command_id", id), ("subject_kind", kind), ("subject_id", subject), ("shell", shell)]
		data = [("commands", [command("1", "target", "3", "sh"), command("2", "finding", "7", "sh"), command("3", "finding", "8", "sh"), command("4", "finding", "7", "powershell")])]
		rows = CheckPage.commands_for(data, [{ kind: "finding", id: "7" }])
		rows.map(|r| Decode.text(r, "command_id")) == ["2", "4", "1"] and CheckPage.shells(rows) == ["powershell", "sh"] and CheckPage.shells([]).is_empty()
	}
}
