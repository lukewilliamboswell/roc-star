import pf.Engine exposing [Elem, Signal]
import pf.Html
import Route
import Decode
import SqlView
import Fmt
import Outcome
import CheckPage
import ProfileView

SuiteView := [].{
	measurement : Decode.Row -> Str
	measurement = |meta| {
		metric = Decode.text(meta, "headline_metric")
		if metric == "instructions" and Decode.text(meta, "counter_verified") == "1" {
			scope = match Decode.text(meta, "counter_scope") {
				"process_user_kernel" => "process user + kernel"
				"thread_user_only" => "thread user space"
				_ => "scope unavailable"
			}
			"Hardware counter · ${Decode.text(meta, "counter_backend")} · ${scope}"
		} else {
			"Wall clock · affected by scheduling and system load"
		}
	}

	filters = [("", "All"), ("solve", "Proofs"), ("model", "Models"), ("fuzz", "Fuzzing"), ("trace_replay", "Traces"), ("bench", "Benchmarks"), ("profile", "Profiles")]

	target_href : Decode.Row, Str -> Str
	target_href = |row, key| Route.link(Route.target(Decode.text(row, "kind"), Decode.uint(row, "target_id")), key)

	color : Outcome.Tone -> Str
	color = |tone| match tone {
		Good => "var(--ok)"
		Caution => "var(--warnc)"
		Bad => "var(--bad)"
		Neutral => "var(--muted)"
	}

	group_of : Decode.Slice, Decode.Row -> Outcome.Group
	group_of = |data, row| Outcome.group({ status: Outcome.status_of(data, row), reading: Outcome.target(data, row) })

	groups : List({ id : Outcome.Group, title : Str, one : Str, many : Str })
	groups = [
		{ id: Attention, title: "Failed or not finished", one: "needs attention", many: "need attention" },
		{ id: Unfinished, title: "No result", one: "has no result", many: "have no result" },
		{ id: NotRun, title: "Not run", one: "was not run", many: "were not run" },
		{ id: Limited, title: "Checked with limits", one: "has limits", many: "have limits" },
		{ id: Unrecorded, title: "Result not recorded", one: "has no recorded result", many: "have no recorded result" },
		{ id: Passed, title: "Passed", one: "passed", many: "passed" },
	]

	tally : Decode.Slice, List(Decode.Row) -> List({ title : Str, text : Str, count : U64, id : Outcome.Group })
	tally = |data, rows| {
		found = rows.map(|r| SuiteView.group_of(data, r))
		SuiteView.groups.map(
			|g| {
				count = found.keep_if(|x| x == g.id).len()
				{
					id: g.id,
					title: g.title,
					count,
					text: "${count.to_str()} ${
						if count == 1 {
							g.one
						} else {
							g.many
						}
					}",
				}
			},
		).keep_if(|g| g.count > 0)
	}

	## The first line of the report. It says "passed" only when every check did.
	headline : Decode.Slice, List(Decode.Row) -> Str
	headline = |data, rows| {
		if rows.is_empty() {
			return "No checks were recorded"
		}
		tallied = SuiteView.tally(data, rows)
		n = |id| tallied.find_first(|c| c.id == id).map_ok(|c| c.count) ?? 0
		checks = |count, one, many| "${count.to_str()} ${
			if count == 1 {
				"check ${one}"
			} else {
				"checks ${many}"
			}
		}"
		if n(Attention) > 0 {
			checks(n(Attention), "needs attention", "need attention")
		} else if n(Unfinished) > 0 {
			checks(n(Unfinished), "has no result", "have no result")
		} else if n(NotRun) > 0 {
			checks(n(NotRun), "was not run", "were not run")
		} else if n(Unrecorded) > 0 {
			"${checks(n(Unrecorded), "has", "have")} no recorded result"
		} else if n(Limited) > 0 {
			"Nothing failed, but ${checks(n(Limited), "has limits", "have limits")}"
		} else {
			"Every check passed"
		}
	}

	## The other results. The headline has said the first one.
	counts : Decode.Slice, List(Decode.Row) -> Str
	counts = |data, rows| {
		all = SuiteView.tally(data, rows)
		told = [Attention, Unfinished, NotRun, Unrecorded, Limited].find_first(|id| all.any(|c| c.id == id)) ?? Passed
		others = all.drop_if(|c| c.id == told).map(|c| c.text)
		match others.last() {
			Err(_) => ""
			Ok(final) => {
				before = others.take_first(others.len() - 1)
				listed = if before.is_empty() {
					final
				} else {
					"${Str.join_with(before, ", ")} and ${final}"
				}
				"Of the ${rows.len().to_str()} checks, ${listed}."
			}
		}
	}

	## What to know about the run itself before reading any result.
	run_state : Decode.Slice, List(Decode.Row) -> Str
	run_state = |data, rows| {
		left = rows.any(|r| Outcome.status_of(data, r) == "not_run")
		match Outcome.run_of(data) {
			Going => "The run is still going. New results appear here."
			Open => if Decode.text(Decode.first(data, "run_meta"), "status").is_empty() {
				""
			} else {
				Outcome.open_run
			}
			Stopped => if left {
				"The run was stopped before every check ran."
			} else {
				"The run was stopped early."
			}
			Ended => if left {
				"The run ended before every check ran."
			} else if Decode.text(Decode.first(data, "run_meta"), "status") == "running" {
				"The run ended before it was complete."
			} else {
				""
			}
		}
	}

	expect {
		row = |id, status, trust| [("target_id", id), ("kind", "model_explore"), ("status", status), ("trust_level", trust)]
		words = |rows| SuiteView.headline([("targets", rows)], rows)
		words([row("1", "passed_bounded", "full")]).starts_with("Nothing failed, but 1 check has limits")
			and words([row("1", "from_the_future", "full")]) == "1 check has no recorded result"
			and words([row("1", "finding", "full"), row("2", "error", "full")]) == "2 checks need attention"
	}

	## When, with what and how the recording was made.
	run_facts : Decode.Slice -> List((Str, Str))
	run_facts = |data| {
		meta = Decode.first(data, "run_meta")
		[
			("Recorded", SuiteView.stamp(Decode.recorded(meta, "started_at_utc"))),
			("roc-star", Decode.recorded(meta, "platform_release")),
			("Roc", Decode.recorded(meta, "roc_version")),
		]
	}

	## "2026-07-01T09:10:11.123Z" as "2026-07-01 09:10 UTC".
	stamp : Str -> Str
	stamp = |raw| {
		bytes = raw.to_utf8()
		if bytes.len() >= 16 and bytes.get(10) == Ok('T') and raw.ends_with("Z") {
			"${Str.from_utf8_lossy(bytes.take_first(10))} ${Str.from_utf8_lossy(bytes.sublist({ start: 11, len: 5 }))} UTC"
		} else {
			raw
		}
	}

	expect SuiteView.stamp("2026-07-01T09:10:11.123Z") == "2026-07-01 09:10 UTC" and SuiteView.stamp("Not recorded") == "Not recorded"

	## Recordings before 0.12 lack roc-star's version. Say so.
	expect {
		facts = SuiteView.run_facts([("run_meta", [[("started_at_utc", "2026-07-01T09:10:11Z"), ("roc_version", "0.1.0"), ("status", "interrupted")]])])
		facts.contains(("roc-star", "Not recorded"))
	}

	## Without `writer_gone` nobody can say that a run is still going. A run
	## that is over has no check that is still running.
	expect {
		page = |status, first| {
			rows = [[("target_id", "1"), ("kind", "fuzz"), ("status", first)], [("target_id", "2"), ("kind", "profile"), ("status", "pending")]]
			data = [("run_meta", [[("status", status)]]), ("targets", rows)]
			(SuiteView.headline(data, rows), SuiteView.counts(data, rows), SuiteView.run_state(data, rows))
		}
		page("running", "running") == ("2 checks have no result", "", "The run did not finish, or is still going.")
			and page("interrupted", "error") == ("1 check needs attention", "Of the 2 checks, 1 was not run.", "The run was stopped before every check ran.")
			and page("error", "running") == ("2 checks were not run", "", "The run ended before every check ran.")
			and page("ok", "finding").2 == "The run ended before every check ran."
	}
	expect {
		page = |gone| {
			rows = [[("target_id", "1"), ("kind", "fuzz"), ("status", "running")], [("target_id", "2"), ("kind", "profile"), ("status", "pending")]]
			data = [("report_file", [[("writer_gone", gone)]]), ("run_meta", [[("status", "running")]]), ("targets", rows)]
			(SuiteView.headline(data, rows), SuiteView.run_state(data, rows), rows.map(|r| Outcome.target(data, r).sentence))
		}
		page("0") == ("2 checks have no result", "The run is still going. New results appear here.", ["This check is running now.", "This check has not started yet."])
			and page("1") == ("2 checks were not run", "The run ended before every check ran.", ["The run ended before this check did, so it has no result.", "The run ended before this check did, so it has no result."])
	}

	## A control that keeps its room while it has nothing to do.
	shown_when : Signal(ctx, Bool) -> Engine.Attr(ctx)
	shown_when = |useful| Engine.class_s(
		useful.map(
			|yes| if yes {
				""
			} else {
				"suite-idle"
			},
		),
	)

	row_time : Decode.Row -> Str
	row_time = |row| {
		if ["pending", "running"].contains(Decode.text(row, "status")) {
			return ""
		}
		match Decode.number(row, "duration_ms") {
			Ok(ms) => CheckPage.duration(ms)
			Err(_) => ""
		}
	}

	## The share of the run each check took, in the order they ran.
	timeline : Decode.Slice, List(Decode.Row), Str -> Str
	timeline = |data, rows, token| {
		timed = rows.fold(
			[],
			|acc, row| match Decode.number(row, "duration_ms") {
				Ok(ms) => if ms > 0 {
					acc.append({ row, ms })
				} else {
					acc
				}
				Err(_) => acc
			},
		)
		total = timed.fold(0.F64, |sum, t| sum + t.ms)
		if timed.len() < 2 or total <= 0 {
			return ""
		}
		# Every check stays wide enough to see and to click.
		least = (776 / timed.len().to_f64() / 2).min(8)
		spare = 776 - least * timed.len().to_f64()
		drawn = timed.fold(
			{ x: 0.F64, parts: [] },
			|acc, t| {
				width = least + t.ms / total * spare
				name = Fmt.xml("${Decode.text(t.row, "name")}: ${CheckPage.duration(t.ms)}, ${Outcome.target(data, t.row).badge.with_ascii_lowercased()}")
				part = "<a href=\"${Fmt.xml(SuiteView.target_href(t.row, token))}\" aria-label=\"${name}\"><rect x=\"${Fmt.fixed(acc.x, 2)}\" y=\"0\" width=\"${Fmt.fixed((width - 1).max(1), 2)}\" height=\"10\" fill=\"${SuiteView.color(Outcome.target(data, t.row).tone)}\"><title>${name}</title></rect></a>"
				{ x: acc.x + width, parts: acc.parts.append(part) }
			},
		)
		"<p class=\"check-note\">Time taken by each check, in the order they ran · ${CheckPage.duration(total)} in total</p><svg class=\"suite-svg\" viewBox=\"0 0 776 10\" preserveAspectRatio=\"none\" role=\"group\" aria-label=\"Time taken by each check\">${Str.join_with(drawn.parts, "")}</svg>"
	}

	check_row : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	check_row = |data, item, token, ahead| {
		href = item.map2(token, SuiteView.target_href)
		reading = data.map2(item, Outcome.target)
		limit = data.map2(item, Outcome.limit_beside_failure)
		Engine.element(
			"a",
			[
				Engine.attr_s("href", href),
				Engine.class("suite-target"),
				Engine.test_id("suite-target"),
				Engine.on("pointerenter", Engine.handle_by(href, |to, _| [ahead.set(to)])),
				Engine.on("focus", Engine.handle_by(href, |to, _| [ahead.set(to)])),
			],
			[
				Html.div(
					"suite-target-identity",
					[
						Html.span_s(item.map(|row| Decode.text(row, "name")), [Engine.class("suite-target-name")]),
						Html.span_s(
							data.map2(
								item,
								|doc, row| {
									kind = Outcome.kind_name(Outcome.kind_of(doc, row))
									module_ = Decode.text(row, "module_hint")
									measured = ProfileView.overview_line(doc, Decode.text(row, "target_id"))
									Str.join_with([kind, module_, measured].drop_if(Str.is_empty), " · ")
								},
							),
							[Engine.class("suite-kind")],
						),
					],
				),
				CheckPage.badge(reading),
				Engine.element(
					"span",
					[Engine.class("suite-summary"), Engine.test_id("suite-reason")],
					[
						CheckPage.rich(reading.map(|r| r.sentence)),
						Engine.when(limit.map(|text| !text.is_empty()), || Engine.element("span", [Engine.class("check-limit")], [CheckPage.rich(limit)]), || Engine.text("")),
					],
				),
				Html.span_s(item.map(SuiteView.row_time), [Engine.class("suite-duration")]),
			],
		)
	}

	## The limits of the whole run. They matter only if something was measured.
	run_gaps : Decode.Slice, List(Decode.Row) -> List(Str)
	run_gaps = |data, rows| if rows.any(|r| Outcome.measures(Decode.text(r, "kind"))) {
		Outcome.run_limits(data).map(|l| l.text)
	} else {
		[]
	}

	## The one place that lists what this run left out.
	not_checked : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	not_checked = |data, inventory, token| {
		limits = data.map2(inventory, Outcome.shared_limits)
		run_wide = data.map2(inventory, SuiteView.run_gaps)
		Engine.element(
			"section",
			[Engine.class("suite-gaps"), Engine.test_id("suite-unchecked")],
			[
				Html.h2("What was not checked", ""),
				Engine.when(
					limits.map2(run_wide, |gs, run| gs.is_empty() and run.is_empty()),
					|| Html.p("The recording lists nothing that was left out.", ""),
					|| Engine.element(
						"ul",
						[],
						[
							Engine.each(
								run_wide.map(|run| Engine.Rows.by_position(run)),
								|gap| Engine.element("li", [], [CheckPage.rich(gap.item()), Html.p("Every benchmark and profile", "suite-gap-checks")]),
							),
							Engine.each(
								limits.map(|gs| Engine.Rows.by_position(gs)),
								|entry| Engine.element(
									"li",
									[],
									[
										CheckPage.rich(entry.item().map(|g| g.limit.text)),
										Html.div(
											"suite-gap-checks",
											[
												Engine.each(
													entry.item().map(|g| Engine.Rows.by_position(g.checks)),
													|check| {
														row = check.item().map(|c| c.row)
														Engine.element(
															"span",
															[],
															[
																Engine.element("a", [Engine.attr_s("href", row.map2(token.lift_row().lift_row(), SuiteView.target_href))], [Engine.text_s(row.map(|r| Decode.text(r, "name")))]),
																Engine.text_s(
																	check.item().map2(
																		data.lift_row().lift_row(),
																		|c, d| {
																			kind = Outcome.kind_name(Outcome.kind_of(d, c.row))
																			if c.figure.is_empty() {
																				" (${kind})"
																			} else {
																				" (${kind}, ${c.figure})"
																			}
																		},
																	),
																),
															],
														)
													},
												),
											],
										),
									],
								),
							),
						],
					),
				),
			],
		)
	}

	about_run : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	about_run = |data, inventory, token| Engine.element(
		"section",
		[Engine.class("suite-about"), Engine.test_id("suite-about")],
		[
			Html.h2("About this run", ""),
			CheckPage.facts(data.map(SuiteView.run_facts)),
			SuiteView.command_line(data.map(|d| Decode.text(Decode.first(d, "run_meta"), "command"))),
			Html.unsafe_html("div", [Engine.class("suite-timeline")], { data, inventory, token }.Engine.Signal.map(|v| SuiteView.timeline(v.data, v.inventory, v.token))),
		],
	)

	experimental : {} -> Elem(ctx)
	experimental = |{}| Engine.element(
		"p",
		[Engine.class("suite-experimental"), Engine.test_id("suite-experimental")],
		[
			Engine.text("This suite report is experimental. "),
			Engine.element("a", [Engine.attr("href", "https://github.com/lukewilliamboswell/roc-star/issues"), Engine.attr("rel", "noreferrer")], [Engine.text("Share feedback on GitHub")]),
			Engine.text("."),
		],
	)

	matrix : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	matrix = |data, inventory, token| {
		modules = inventory.map(
			|rows| {
				named = rows.fold(
					[],
					|seen, row| {
						name = Decode.text(row, "module_hint")
						if name.is_empty() or seen.contains(name) {
							seen
						} else {
							seen.append(name)
						}
					},
				)
				has_unassigned = rows.any(|r| Decode.text(r, "module_hint").is_empty())
				if has_unassigned and !named.is_empty() {
					named.append("")
				} else {
					named
				}
			},
		)
		debug_off = data.map(|d| Decode.text(Decode.first(d, "run_meta"), "debug_info") == "0")
		columns = SuiteView.filters.drop_first(1).keep_if(|(kind, _)| kind != "trace_replay")
		Html.div(
			"",
			[
				Html.h2("What each module is checked with", ""),
				Engine.when(
					modules.map(|names| !names.is_empty()),
					|| Html.p("A dot means the module has no check of that kind.", "muted"),
					|| Engine.text(""),
				),
				Engine.when(
					modules.map(|names| names.is_empty()),
					|| Html.p_s(
						debug_off.map(
							|off| if off {
								"No Roc module names were captured because debug symbols were off. Rebuild with --debug to map checks to modules."
							} else {
								"This run has no recorded module associations."
							},
						),
						[Engine.class("muted")],
					),
					|| {
						Html.div(
							"suite-table-wrap",
							[
								Engine.element(
									"table",
									[Engine.class("suite-table")],
									[
										Engine.element("thead", [], [Engine.element("tr", [], [Engine.element("th", [], [Engine.text("Module")])].concat(columns.map(|(_, label)| Engine.element("th", [], [Engine.text(label)]))))]),
										Engine.element(
											"tbody",
											[],
											[
												Engine.each(
													modules.map(|xs| Engine.Rows.distinct(xs, |name| name)),
													|module_| {
														name = module_.field(|value| value)
														entries = inventory.lift_row().map2(
															name,
															|rows, current| rows.keep_if(
																|r| {
																	Decode.text(r, "module_hint") == current
																},
															),
														)
														Engine.element(
															"tr",
															[],
															[
																Engine.element(
																	"th",
																	[Engine.attr("scope", "row")],
																	[
																		Engine.text_s(
																			name.map(
																				|hint| if hint.is_empty() {
																					"No module"
																				} else {
																					hint
																				},
																			),
																		),
																	],
																),
															].concat(
																columns.map(
																	|(kind, _)| {
																		matching = entries.map(|rows| rows.keep_if(|r| Decode.text(r, "kind").starts_with(kind)))
																		Engine.element(
																			"td",
																			[],
																			[
																				Engine.when(matching.map(|rows| rows.is_empty()), || Engine.element("span", [Engine.class("muted"), Engine.attr("aria-label", "No check")], [Engine.text("·")]), || Engine.text("")),
																				Engine.each(
																					matching.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))),
																					|target| {
																						item = target.field(|r| r)
																						Engine.element(
																							"a",
																							[Engine.class("suite-matrix-check"), Engine.attr_s("href", item.map2(token.lift_row().lift_row(), SuiteView.target_href)), Engine.attr_s("aria-label", data.lift_row().lift_row().map2(item, |d, r| "${Decode.text(r, "name")}: ${Outcome.target(d, r).badge}"))],
																							[
																								Engine.element("span", [Engine.class_s(data.lift_row().lift_row().map2(item, |d, r| "suite-dot ${Outcome.tone_class(Outcome.target(d, r).tone)}")), Engine.attr("aria-hidden", "true")], []),
																								Engine.text_s(item.map(|r| Decode.text(r, "name"))),
																								Html.span_s(data.lift_row().lift_row().map2(item, |d, r| Outcome.target(d, r).badge), [Engine.class("suite-kind")]),
																							],
																						)
																					},
																				),
																			],
																		)
																	},
																),
															),
														)
													},
												),
											],
										),
									],
								),
							],
						)
					},
				),
			],
		)
	}

	outcomes = SuiteView.groups.map(|g| g.title)

	fold_case : Str -> Str
	fold_case = |s| Str.from_utf8_lossy(
		s.to_utf8().map(
			|b| if b >= 'A' and b <= 'Z' {
				b + 32
			} else {
				b
			},
		),
	)

	visible : Decode.Slice, List(Decode.Row), Str, Str, Str -> List(Decode.Row)
	visible = |data, rows, kind, outcome, query| {
		needle = SuiteView.fold_case(query.trim())
		rows.keep_if(
			|r|
				(kind.is_empty() or Outcome.kind_of(data, r).starts_with(kind))
					and (outcome == "All results" or SuiteView.groups.any(|g| g.title == outcome and g.id == SuiteView.group_of(data, r)))
					and (needle.is_empty()
						or SuiteView.fold_case(Decode.text(r, "name")).contains(needle)
						or SuiteView.fold_case(Decode.text(r, "module_hint")).contains(needle)),
		)
	}

	command_line : Signal(ctx, Str) -> Elem(ctx)
	command_line = |command| Html.div(
		"suite-command",
		[
			Engine.element("span", [Engine.class("suite-kind")], [Engine.text("Command")]),
			Engine.when(
				command.map(|c| c.is_empty()),
				|| Engine.text("Not recorded"),
				|| Engine.element("code", [Engine.test_id("suite-command")], [Engine.text_s(command)]),
			),
		],
	)

	## `held` keeps the order of the run after a run that the reader watched, so
	## that no row moves until they ask for it.
	Panel : { filter : Str, outcome : Str, query : Str, held : Bool }

	initial : SuiteView.Panel
	initial = { filter: "", outcome: "All results", query: "", held: False }

	overview_tab : Route.Page -> Str
	overview_tab = |page| match page {
		Modules => "coverage"
		Sql => "sql"
		_ => "checks"
	}

	overview_tab_link : Route.Page, Str, Signal(ctx, Str), Signal(ctx, Str), Str, (Route.Location -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	overview_tab_link = |page, id, active_tab, token, label, go| {
		href = token.map(|tok| Route.link(page, tok))
		Engine.element(
			"a",
			[
				Engine.attr_s("href", href),
				Engine.attr_presence(
					"aria-current",
					active_tab.map(
						|t| if t == id {
							Present("page")
						} else {
							Absent
						},
					),
				),
				Engine.class_s(
					active_tab.map(
						|t| if t == id {
							"tab active"
						} else {
							"tab"
						},
					),
				),
				Engine.on_click(
					Engine.handle_by(
						href,
						|url, click| if click.ctrl or click.meta or click.shift or click.alt {
							[]
						} else {
							go(Route.parse(url))
						},
					),
				),
			],
			[Engine.text(label)],
		)
	}

	overview : Signal(ctx, Decode.Slice), Signal(ctx, Route.Location), Engine.State(ctx, SuiteView.Panel), Engine.Cell(st, Str), Str, (Route.Location -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	overview = |data, location, panel, ahead, shortcut, go| {
		inventory = data.map(|d| Decode.rows(d, "targets"))
		token = location.map(|loc| loc.token)
		active_tab = location.map(|loc| SuiteView.overview_tab(loc.page))
		state = panel.signal()
		open = data.map(|d| Outcome.run_of(d) == Going)
		in_order = open.map2(state, |going, s| going or s.held)
		shown = { data, inventory, state }.Engine.Signal.map(|v| SuiteView.visible(v.data, v.inventory, v.state.filter, v.state.outcome, v.state.query))
		Html.div(
			"",
			[
				Engine.element(
					"header",
					[
						Engine.class_s(
							in_order.map(
								|live| if live {
									"suite-run-heading suite-live"
								} else {
									"suite-run-heading"
								},
							),
						),
					],
					[
						Engine.element("h1", [Engine.test_id("suite-title")], [Engine.text_s(data.map2(inventory, SuiteView.headline))]),
						Html.p_s(data.map2(inventory, SuiteView.run_state), [Engine.test_id("suite-run-state")]),
						Html.p_s(data.map2(inventory, SuiteView.counts), [Engine.test_id("suite-counts")]),
					],
				),
				Engine.element(
					"nav",
					[Engine.class("tabs suite-lens-tabs"), Engine.attr("aria-label", "Report views")],
					[
						SuiteView.overview_tab_link(Suite, "checks", active_tab, token, "Checks", go),
						SuiteView.overview_tab_link(Modules, "coverage", active_tab, token, "By module", go),
						SuiteView.overview_tab_link(Sql, "sql", active_tab, token, "Query with SQL", go),
					],
				),
				Engine.switch(
					active_tab,
					["checks", "coverage", "sql"],
					|tab| if tab == "sql" {
						SqlView.view(token, shortcut)
					} else if tab == "coverage" {
						Html.div("suite-checks", [SuiteView.matrix(data, inventory, token), SuiteView.experimental({})])
					} else {
						Html.div(
							"suite-checks",
							[
								Engine.when(
									inventory.map(|all| all.len() > 2),
									|| Html.div(
										"suite-check-tools",
										[
											Html.div(
												"suite-filters",
												SuiteView.filters.map(
													|(kind, label)| Engine.when(
														data.map2(inventory, |d, all| kind.is_empty() or all.any(|r| Outcome.kind_of(d, r).starts_with(kind))),
														|| Html.button(
															label,
															[
																Engine.class_s(
																	state.map(
																		|s| if s.filter == kind {
																			"active"
																		} else {
																			""
																		},
																	),
																),
																Engine.attr_s(
																	"aria-pressed",
																	state.map(
																		|s| if s.filter == kind {
																			"true"
																		} else {
																			"false"
																		},
																	),
																),
															],
															panel.update(|s| { ..s, filter: kind }),
														),
														|| Engine.text(""),
													),
												),
											),
											Html.select(
												Engine.const("Filter by result"),
												state.map(|s| s.outcome),
												Engine.const(Engine.Rows.distinct(SuiteView.outcomes.prepend("All results"), |v| v)),
												{ key: |v| v, label: |v| v },
												[Engine.test_id("suite-outcome")],
												panel.set_value(
													|s, event| match event {
														Chose(outcome) => { ..s, outcome }
														NotOffered => s
													},
												),
											),
											Html.text_input(
												Engine.const("Search checks by name or module"),
												"search",
												state.map(|s| s.query),
												[
													Engine.class("suite-search"),
													Engine.test_id("suite-search"),
													Engine.attr("placeholder", "Search name or module"),
												],
												panel.set_value(|s, query| { ..s, query }),
											),
											Html.span_s(
												shown.map2(inventory, |rows, all| "${rows.len().to_str()} of ${all.len().to_str()}"),
												[
													Engine.class("suite-match-count"),
													Engine.test_id("suite-match-count"),
													Engine.attr("role", "status"),
													Engine.attr_s("style", inventory.map(|all| "min-width:${(all.len().to_str().count_utf8_bytes() * 2 + 4).to_str()}ch")),
												],
											),
											# Always there, so that the controls beside it stay in place.
											Html.button(
												"Reset filters",
												[
													Engine.test_id("suite-reset"),
													SuiteView.shown_when(state.map(|s| { ..s, held: False } != SuiteView.initial)),
												],
												panel.update(|s| { ..SuiteView.initial, held: s.held }),
											),
										],
									),
									|| Engine.text(""),
								),
								Engine.when(shown.map2(inventory, |rows, all| rows.is_empty() and !all.is_empty()), || Html.p("No checks match these filters.", "muted"), || Engine.text("")),
								Engine.when(
									in_order,
									|| Html.div(
										"suite-group suite-live",
										[
											Html.div(
												"suite-live-head",
												[
													Html.h2("In the order of the run", ""),
													Html.button("Group by result", [Engine.test_id("suite-group"), SuiteView.shown_when(open.map(|going| !going))], panel.update(|s| { ..s, held: False })),
												],
											),
											Html.div("", [Engine.each(shown.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))), |r| SuiteView.check_row(data.lift_row(), r.field(|row| row), token.lift_row(), ahead))]),
										],
									),
									|| Html.div(
										"",
										SuiteView.groups.map(
											|g| {
												rows = data.map2(shown, |d, all| all.keep_if(|row| SuiteView.group_of(d, row) == g.id))
												Engine.when(
													rows.map(|rs| !rs.is_empty()),
													|| Html.div(
														"suite-group",
														[
															Engine.element("h2", [], [Engine.text_s(rows.map(|rs| "${g.title} (${rs.len().to_str()})"))]),
															Html.div(
																"",
																[
																	Engine.each(rows.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))), |r| SuiteView.check_row(data.lift_row(), r.field(|row| row), token.lift_row(), ahead)),
																],
															),
														],
													),
													|| Engine.text(""),
												)
											},
										),
									),
								),
								SuiteView.not_checked(data, inventory, token),
								SuiteView.about_run(data, inventory, token),
								SuiteView.experimental({}),
							],
						)
					},
				),

			],
		)
	}
}
